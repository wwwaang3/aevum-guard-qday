// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

import {IAevumGuard} from "./interfaces/IAevumGuard.sol";
import {RollingWindowLib} from "./libraries/RollingWindowLib.sol";

/// @title AevumGuard
/// @notice Non-custodial AI agent payment guard and programmable milestone escrow for tUSD8 on QDay Aevum.
/// @dev Direct payments pull tUSD8 directly from `owner` to `merchant` on execution (zero idle custody,
///      zero protocol fee). Escrowed funds are strictly isolated per escrowId and accounted for by
///      `totalEscrowedBalance`.
contract AevumGuard is IAevumGuard, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using RollingWindowLib for RollingWindowLib.HourlyBucket[24];

    // -------------------------------------------------------------------------
    // Constants & Immutables
    // -------------------------------------------------------------------------

    uint256 public constant MAX_BATCH_SIZE = 50;
    uint256 public constant MAX_MILESTONES = 20;
    uint64 public constant DISPUTE_GRACE_PERIOD = 7 days;

    IERC20 public immutable token;

    // -------------------------------------------------------------------------
    // Storage
    // -------------------------------------------------------------------------

    uint256 public nextEscrowId = 1;
    uint256 public totalEscrowedBalance;

    mapping(address owner => bool) public ownerPaused;
    mapping(address owner => mapping(address agent => AgentPolicy)) private _policies;
    mapping(address owner => mapping(address agent => uint64)) private _policyNonces;
    mapping(address owner => mapping(address agent => mapping(uint64 nonce => mapping(address merchant => bool))))
        private _merchantAllowlist;
    mapping(address owner => mapping(address agent => RollingWindowLib.HourlyBucket[24]))
        private _rollingBuckets;
    mapping(address owner => mapping(bytes32 invoiceId => bool)) public usedInvoices;

    mapping(uint256 escrowId => Escrow) private _escrows;
    mapping(uint256 escrowId => Milestone[]) private _milestones;

    // -------------------------------------------------------------------------
    // Constructor
    // -------------------------------------------------------------------------

    constructor(address token_) {
        if (token_ == address(0)) revert ZeroAddress();
        token = IERC20(token_);
    }

    // -------------------------------------------------------------------------
    // Policy & Circuit-Breaker Management (Owner)
    // -------------------------------------------------------------------------

    /// @notice Configures or updates a spend policy for `agent` under `msg.sender` and optionally
    ///         seeds an initial merchant allowlist.
    /// @dev Preserves existing `frozen` state when updating an active policy so re-configuring limits
    ///      cannot accidentally unfreeze a compromised agent.
    function configureAgentPolicy(
        address agent,
        uint256 maxPerTx,
        uint256 dailyLimit,
        uint64 expiry,
        address[] calldata allowedMerchants
    ) external {
        if (agent == address(0)) revert ZeroAddress();
        if (maxPerTx == 0 || dailyLimit == 0 || maxPerTx > dailyLimit) revert InvalidPolicyLimits();
        if (expiry != 0 && expiry <= block.timestamp) revert InvalidExpiry();

        AgentPolicy storage policy = _policies[msg.sender][agent];
        policy.maxPerTx = maxPerTx;
        policy.dailyLimit = dailyLimit;
        policy.expiry = expiry;
        policy.active = true;

        uint64 nonce = _policyNonces[msg.sender][agent];
        for (uint256 i = 0; i < allowedMerchants.length; ++i) {
            address merchant = allowedMerchants[i];
            if (merchant == address(0)) revert ZeroAddress();
            _merchantAllowlist[msg.sender][agent][nonce][merchant] = true;
            emit MerchantAllowlistUpdated(msg.sender, agent, merchant, true);
        }

        emit AgentPolicyConfigured(msg.sender, agent, maxPerTx, dailyLimit, expiry, nonce);
    }

    /// @notice Grants or revokes an individual merchant on `agent`'s active allowlist.
    function setMerchantAllowlist(address agent, address merchant, bool allowed) external {
        if (!_policies[msg.sender][agent].active) revert PolicyNotActive(msg.sender, agent);
        if (merchant == address(0)) revert ZeroAddress();

        uint64 nonce = _policyNonces[msg.sender][agent];
        _merchantAllowlist[msg.sender][agent][nonce][merchant] = allowed;
        emit MerchantAllowlistUpdated(msg.sender, agent, merchant, allowed);
    }

    /// @notice Batch-updates merchant allowlist entries for `agent`.
    function setMerchantAllowlistBatch(address agent, address[] calldata merchants, bool allowed) external {
        if (!_policies[msg.sender][agent].active) revert PolicyNotActive(msg.sender, agent);
        uint64 nonce = _policyNonces[msg.sender][agent];

        for (uint256 i = 0; i < merchants.length; ++i) {
            address merchant = merchants[i];
            if (merchant == address(0)) revert ZeroAddress();
            _merchantAllowlist[msg.sender][agent][nonce][merchant] = allowed;
            emit MerchantAllowlistUpdated(msg.sender, agent, merchant, allowed);
        }
    }

    /// @notice Instantly freezes `agent` without wiping allowlist or rolling 24h spend history.
    function freezeAgent(address agent) external {
        AgentPolicy storage policy = _policies[msg.sender][agent];
        if (!policy.active) revert PolicyNotActive(msg.sender, agent);
        policy.frozen = true;
        emit AgentFrozen(msg.sender, agent);
    }

    /// @notice Unfreezes a previously frozen `agent`.
    function unfreezeAgent(address agent) external {
        AgentPolicy storage policy = _policies[msg.sender][agent];
        if (!policy.active) revert PolicyNotActive(msg.sender, agent);
        policy.frozen = false;
        emit AgentUnfrozen(msg.sender, agent);
    }

    /// @notice Permanently revokes `agent`'s policy and invalidates all prior merchant allowlist entries
    ///         in O(1) by incrementing the agent's policy nonce.
    /// @dev Rolling 24h spend buckets are intentionally preserved so re-authorizing the same agent
    ///      address cannot bypass its 24h rolling window.
    function revokeAgent(address agent) external {
        AgentPolicy storage policy = _policies[msg.sender][agent];
        if (!policy.active) revert PolicyNotActive(msg.sender, agent);

        delete _policies[msg.sender][agent];
        uint64 newNonce = _policyNonces[msg.sender][agent] + 1;
        _policyNonces[msg.sender][agent] = newNonce;

        emit AgentRevoked(msg.sender, agent, newNonce);
    }

    /// @notice Emergency circuit breaker pausing or unpausing all agents for `msg.sender`.
    function setOwnerGlobalPause(bool paused) external {
        ownerPaused[msg.sender] = paused;
        emit OwnerGlobalPauseUpdated(msg.sender, paused);
    }

    // -------------------------------------------------------------------------
    // Guarded Direct & Batch Payments (Agent)
    // -------------------------------------------------------------------------

    /// @notice Executes a single non-custodial tUSD8 payment from `intent.owner` to `intent.merchant`
    ///         authorized by `msg.sender`'s active agent policy.
    function executePayment(PaymentIntent calldata intent) external nonReentrant {
        _executeSinglePayment(msg.sender, intent);
    }

    /// @notice Atomically executes a batch of guarded tUSD8 payments for `msg.sender`.
    /// @dev Cumulative rolling 24h limits and invoice deduplication are enforced sequentially across
    ///      every item in the batch.
    function executeBatchPayments(PaymentIntent[] calldata intents) external nonReentrant {
        uint256 len = intents.length;
        if (len == 0 || len > MAX_BATCH_SIZE) revert InvalidBatchLength();

        uint256 totalAmount = 0;
        for (uint256 i = 0; i < len; ++i) {
            totalAmount += _executeSinglePayment(msg.sender, intents[i]);
        }

        emit BatchPaymentsExecuted(msg.sender, len, totalAmount);
    }

    // -------------------------------------------------------------------------
    // Programmable Milestone Escrow
    // -------------------------------------------------------------------------

    /// @notice Creates a milestone-based tUSD8 escrow funded from `params.payer`.
    /// @dev May be called directly by `params.payer`, or by an authorized agent (which subjects the
    ///      full escrow amount to the agent's spend policy, merchant allowlist, and rolling 24h limit).
    function createEscrow(CreateEscrowParams calldata params)
        external
        nonReentrant
        returns (uint256 escrowId)
    {
        if (params.payer == address(0)) revert ZeroAddress();
        if (params.merchant == address(0) || params.merchant == params.payer) revert InvalidMerchant();
        if (params.arbiter == params.payer || params.arbiter == params.merchant) revert InvalidArbiter();

        uint256 milestoneCount = params.milestoneAmounts.length;
        if (milestoneCount == 0 || milestoneCount > MAX_MILESTONES) revert InvalidMilestones();
        if (params.timeoutAt <= block.timestamp) revert InvalidTimeout();
        if (params.invoiceId == bytes32(0)) revert InvalidInvoiceId();
        if (usedInvoices[params.payer][params.invoiceId]) {
            revert InvoiceAlreadyPaid(params.payer, params.invoiceId);
        }

        uint256 totalAmount = 0;
        for (uint256 i = 0; i < milestoneCount; ++i) {
            uint256 mAmount = params.milestoneAmounts[i];
            if (mAmount == 0) revert InvalidAmount();
            totalAmount += mAmount;
        }

        address initiatorAgent = address(0);
        if (msg.sender != params.payer) {
            initiatorAgent = msg.sender;
            _validateAndRecordSpend(
                params.payer,
                msg.sender,
                params.merchant,
                totalAmount,
                params.invoiceId,
                params.validAfter,
                params.validBefore
            );
        } else {
            _validateBoundedValidityIfSet(params.validAfter, params.validBefore);
            usedInvoices[params.payer][params.invoiceId] = true;
        }

        escrowId = nextEscrowId++;

        // casting to 'uint64' is safe for unix timestamps until year 584 billion AD
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 createdAtTs = uint64(block.timestamp);
        _escrows[escrowId] = Escrow({
            payer: params.payer,
            merchant: params.merchant,
            arbiter: params.arbiter,
            initiatorAgent: initiatorAgent,
            createdAt: createdAtTs,
            timeoutAt: params.timeoutAt,
            totalAmount: totalAmount,
            releasedAmount: 0,
            releasedCount: 0,
            status: EscrowStatus.Active,
            agentCanRelease: initiatorAgent != address(0) && params.agentCanRelease
        });

        Milestone[] storage milestones = _milestones[escrowId];
        for (uint256 i = 0; i < milestoneCount; ++i) {
            milestones.push(Milestone({amount: params.milestoneAmounts[i], released: false}));
        }

        totalEscrowedBalance += totalAmount;
        token.safeTransferFrom(params.payer, address(this), totalAmount);

        emit EscrowCreated(
            escrowId,
            params.payer,
            params.merchant,
            params.arbiter,
            initiatorAgent,
            totalAmount,
            milestoneCount,
            params.timeoutAt,
            params.invoiceId
        );
    }

    /// @notice Releases a specific milestone from an active escrow to the merchant.
    function releaseMilestone(uint256 escrowId, uint256 milestoneIndex) external nonReentrant {
        Escrow storage escrow = _escrows[escrowId];
        if (escrow.status == EscrowStatus.None) revert EscrowNotFound(escrowId);
        if (escrow.status != EscrowStatus.Active) revert EscrowNotActive(escrowId, escrow.status);

        bool isPayer = msg.sender == escrow.payer;
        bool isAllowedAgent = escrow.agentCanRelease && msg.sender == escrow.initiatorAgent
            && _isAgentOperational(escrow.payer, msg.sender);
        if (!isPayer && !isAllowedAgent) revert UnauthorizedCaller(msg.sender);

        Milestone[] storage milestones = _milestones[escrowId];
        if (milestoneIndex >= milestones.length) revert InvalidMilestoneIndex(escrowId, milestoneIndex);

        Milestone storage milestone = milestones[milestoneIndex];
        if (milestone.released) revert MilestoneAlreadyReleased(escrowId, milestoneIndex);

        uint256 amount = milestone.amount;
        milestone.released = true;
        escrow.releasedAmount += amount;
        escrow.releasedCount += 1;
        totalEscrowedBalance -= amount;

        bool completed = escrow.releasedCount == milestones.length;
        if (completed) {
            escrow.status = EscrowStatus.Completed;
        }

        token.safeTransfer(escrow.merchant, amount);
        emit MilestoneReleased(escrowId, milestoneIndex, escrow.merchant, amount, msg.sender);

        if (completed) {
            emit EscrowCompleted(escrowId);
        }
    }

    /// @notice Freezes milestone releases on an active escrow and puts it into `Disputed` state.
    function disputeEscrow(uint256 escrowId, string calldata reason) external {
        Escrow storage escrow = _escrows[escrowId];
        if (escrow.status == EscrowStatus.None) revert EscrowNotFound(escrowId);
        if (escrow.status != EscrowStatus.Active) revert EscrowNotActive(escrowId, escrow.status);
        if (msg.sender != escrow.payer && msg.sender != escrow.merchant) {
            revert UnauthorizedCaller(msg.sender);
        }

        escrow.status = EscrowStatus.Disputed;
        emit EscrowDisputed(escrowId, msg.sender, reason);
    }

    /// @notice Resolves a disputed escrow by splitting remaining funds according to `merchantBps`
    ///         (0..10_000) between merchant and payer.
    function resolveDispute(uint256 escrowId, uint16 merchantBps) external nonReentrant {
        Escrow storage escrow = _escrows[escrowId];
        if (escrow.status == EscrowStatus.None) revert EscrowNotFound(escrowId);
        if (escrow.status != EscrowStatus.Disputed) revert EscrowNotDisputed(escrowId, escrow.status);
        if (escrow.arbiter == address(0) || msg.sender != escrow.arbiter) {
            revert UnauthorizedCaller(msg.sender);
        }
        if (merchantBps > 10_000) revert InvalidBps(merchantBps);

        uint256 remaining = escrow.totalAmount - escrow.releasedAmount;
        if (remaining == 0) revert NoRemainingEscrowBalance(escrowId);

        uint256 toMerchant = (remaining * merchantBps) / 10_000;
        uint256 toPayer = remaining - toMerchant;

        escrow.releasedAmount += toMerchant;
        escrow.status = EscrowStatus.Resolved;
        totalEscrowedBalance -= remaining;

        if (toMerchant > 0) {
            token.safeTransfer(escrow.merchant, toMerchant);
        }
        if (toPayer > 0) {
            token.safeTransfer(escrow.payer, toPayer);
        }

        emit DisputeResolved(escrowId, msg.sender, merchantBps, toMerchant, toPayer);
    }

    /// @notice Refunds remaining unreleased escrow balance to `payer` after timeout.
    /// @dev Active escrows refund at `timeoutAt`. Disputed escrows with an arbiter allow a
    ///      `DISPUTE_GRACE_PERIOD` (7 days) after `timeoutAt` as a liveness guarantee.
    function refundAfterTimeout(uint256 escrowId) external nonReentrant {
        Escrow storage escrow = _escrows[escrowId];
        if (escrow.status == EscrowStatus.None) revert EscrowNotFound(escrowId);

        if (escrow.status == EscrowStatus.Active) {
            if (block.timestamp < escrow.timeoutAt) {
                revert TimeoutNotReached(escrow.timeoutAt, block.timestamp);
            }
        } else if (escrow.status == EscrowStatus.Disputed) {
            uint256 availableAt = escrow.arbiter == address(0)
                ? uint256(escrow.timeoutAt)
                : uint256(escrow.timeoutAt) + DISPUTE_GRACE_PERIOD;
            if (block.timestamp < availableAt) {
                revert TimeoutNotReached(availableAt, block.timestamp);
            }
        } else {
            revert EscrowNotRefundable(escrowId);
        }

        uint256 remaining = escrow.totalAmount - escrow.releasedAmount;
        if (remaining == 0) revert NoRemainingEscrowBalance(escrowId);

        escrow.status = EscrowStatus.Refunded;
        totalEscrowedBalance -= remaining;

        token.safeTransfer(escrow.payer, remaining);
        emit EscrowRefunded(escrowId, escrow.payer, remaining);
    }

    // -------------------------------------------------------------------------
    // Views & Deterministic Helpers
    // -------------------------------------------------------------------------

    function rolling24hSpent(address owner, address agent) external view returns (uint256) {
        return _rollingBuckets[owner][agent].currentSpent(block.timestamp);
    }

    function isMerchantAllowed(address owner, address agent, address merchant) external view returns (bool) {
        if (!_policies[owner][agent].active || merchant == address(0)) return false;
        uint64 nonce = _policyNonces[owner][agent];
        return _merchantAllowlist[owner][agent][nonce][merchant];
    }

    function getAgentPolicy(address owner, address agent) external view returns (PolicyView memory viewData) {
        AgentPolicy memory policy = _policies[owner][agent];
        uint256 spent = _rollingBuckets[owner][agent].currentSpent(block.timestamp);
        uint256 remaining = policy.dailyLimit > spent ? policy.dailyLimit - spent : 0;

        viewData = PolicyView({
            maxPerTx: policy.maxPerTx,
            dailyLimit: policy.dailyLimit,
            rolling24hSpent: spent,
            remainingDailyAllowance: policy.active ? remaining : 0,
            expiry: policy.expiry,
            policyNonce: _policyNonces[owner][agent],
            active: policy.active,
            frozen: policy.frozen,
            ownerPaused: ownerPaused[owner]
        });
    }

    function getEscrow(uint256 escrowId)
        external
        view
        returns (Escrow memory escrowData, Milestone[] memory milestonesData)
    {
        escrowData = _escrows[escrowId];
        if (escrowData.status == EscrowStatus.None) revert EscrowNotFound(escrowId);
        milestonesData = _milestones[escrowId];
    }

    function computeInvoiceId(
        address owner,
        address agent,
        address merchant,
        uint256 amount,
        uint64 validAfter,
        uint64 validBefore,
        bytes32 salt
    ) external view returns (bytes32) {
        return keccak256(
            abi.encode(block.chainid, address(this), owner, agent, merchant, amount, validAfter, validBefore, salt)
        );
    }

    /// @notice Zero-gas preflight check for agents and frontends via `eth_call`.
    function previewPaymentCheck(address agent, PaymentIntent calldata intent)
        external
        view
        returns (bool valid, PolicyCheckStatus status, uint256 currentRolling24h, uint256 dailyLimit)
    {
        AgentPolicy memory policy = _policies[intent.owner][agent];
        currentRolling24h = _rollingBuckets[intent.owner][agent].currentSpent(block.timestamp);
        dailyLimit = policy.dailyLimit;

        if (ownerPaused[intent.owner]) return (false, PolicyCheckStatus.OwnerPaused, currentRolling24h, dailyLimit);
        if (!policy.active) return (false, PolicyCheckStatus.PolicyInactive, currentRolling24h, dailyLimit);
        if (policy.frozen) return (false, PolicyCheckStatus.AgentFrozen, currentRolling24h, dailyLimit);
        if (policy.expiry != 0 && block.timestamp > policy.expiry) {
            return (false, PolicyCheckStatus.PolicyExpired, currentRolling24h, dailyLimit);
        }

        uint64 nonce = _policyNonces[intent.owner][agent];
        if (intent.merchant == address(0) || !_merchantAllowlist[intent.owner][agent][nonce][intent.merchant]) {
            return (false, PolicyCheckStatus.MerchantNotAllowed, currentRolling24h, dailyLimit);
        }
        if (intent.amount == 0) return (false, PolicyCheckStatus.InvalidAmount, currentRolling24h, dailyLimit);
        if (intent.amount > policy.maxPerTx) {
            return (false, PolicyCheckStatus.MaxPerTxExceeded, currentRolling24h, dailyLimit);
        }
        if (intent.invoiceId == bytes32(0)) {
            return (false, PolicyCheckStatus.InvalidInvoiceId, currentRolling24h, dailyLimit);
        }
        if (usedInvoices[intent.owner][intent.invoiceId]) {
            return (false, PolicyCheckStatus.InvoiceAlreadyPaid, currentRolling24h, dailyLimit);
        }
        if (intent.validBefore == 0 || intent.validBefore < intent.validAfter) {
            return (false, PolicyCheckStatus.InvalidValidityWindow, currentRolling24h, dailyLimit);
        }
        if (block.timestamp < intent.validAfter) {
            return (false, PolicyCheckStatus.PaymentNotYetValid, currentRolling24h, dailyLimit);
        }
        if (block.timestamp > intent.validBefore) {
            return (false, PolicyCheckStatus.PaymentExpired, currentRolling24h, dailyLimit);
        }
        if (intent.amount > policy.dailyLimit || currentRolling24h > policy.dailyLimit - intent.amount) {
            return (false, PolicyCheckStatus.DailyLimitExceeded, currentRolling24h, dailyLimit);
        }

        return (true, PolicyCheckStatus.Valid, currentRolling24h, dailyLimit);
    }

    // -------------------------------------------------------------------------
    // Internal Helpers
    // -------------------------------------------------------------------------

    function _executeSinglePayment(address agent, PaymentIntent calldata intent) internal returns (uint256) {
        uint256 newRolling = _validateAndRecordSpend(
            intent.owner,
            agent,
            intent.merchant,
            intent.amount,
            intent.invoiceId,
            intent.validAfter,
            intent.validBefore
        );

        token.safeTransferFrom(intent.owner, intent.merchant, intent.amount);

        emit PaymentExecuted(intent.owner, agent, intent.merchant, intent.amount, intent.invoiceId, newRolling);
        return intent.amount;
    }

    function _validateAndRecordSpend(
        address owner,
        address agent,
        address merchant,
        uint256 amount,
        bytes32 invoiceId,
        uint64 validAfter,
        uint64 validBefore
    ) internal returns (uint256 newRolling) {
        if (ownerPaused[owner]) revert OwnerGloballyPaused(owner);

        AgentPolicy memory policy = _policies[owner][agent];
        if (!policy.active) revert PolicyNotActive(owner, agent);
        if (policy.frozen) revert AgentIsFrozen(owner, agent);
        if (policy.expiry != 0 && block.timestamp > policy.expiry) {
            revert PolicyExpired(policy.expiry, block.timestamp);
        }

        uint64 nonce = _policyNonces[owner][agent];
        if (merchant == address(0) || !_merchantAllowlist[owner][agent][nonce][merchant]) {
            revert MerchantNotAllowed(owner, agent, merchant);
        }

        if (amount == 0) revert InvalidAmount();
        if (amount > policy.maxPerTx) revert MaxPerTxExceeded(amount, policy.maxPerTx);

        if (invoiceId == bytes32(0)) revert InvalidInvoiceId();
        if (usedInvoices[owner][invoiceId]) revert InvoiceAlreadyPaid(owner, invoiceId);

        if (validBefore == 0 || validBefore < validAfter) revert InvalidValidityWindow();
        if (block.timestamp < validAfter) revert PaymentNotYetValid(validAfter, block.timestamp);
        if (block.timestamp > validBefore) revert PaymentExpired(validBefore, block.timestamp);

        usedInvoices[owner][invoiceId] = true;
        newRolling = _rollingBuckets[owner][agent].recordSpend(block.timestamp, amount, policy.dailyLimit);
    }

    function _validateBoundedValidityIfSet(uint64 validAfter, uint64 validBefore) internal view {
        if (validAfter != 0 && block.timestamp < validAfter) {
            revert PaymentNotYetValid(validAfter, block.timestamp);
        }
        if (validBefore != 0) {
            if (validBefore < validAfter) revert InvalidValidityWindow();
            if (block.timestamp > validBefore) revert PaymentExpired(validBefore, block.timestamp);
        }
    }

    function _isAgentOperational(address owner, address agent) internal view returns (bool) {
        if (ownerPaused[owner]) return false;
        AgentPolicy memory policy = _policies[owner][agent];
        if (!policy.active || policy.frozen) return false;
        if (policy.expiry != 0 && block.timestamp > policy.expiry) return false;
        return true;
    }
}
