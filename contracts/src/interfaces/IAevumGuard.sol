// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title IAevumGuard
/// @notice Interface, data types, events, and custom errors for the AevumGuard AI agent payment guard
///         and programmable milestone escrow protocol on QDay Aevum Testnet (tUSD8).
interface IAevumGuard {
    // -------------------------------------------------------------------------
    // Enums
    // -------------------------------------------------------------------------

    enum EscrowStatus {
        None,
        Active,
        Disputed,
        Completed,
        Refunded,
        Resolved
    }

    enum PolicyCheckStatus {
        Valid,
        OwnerPaused,
        PolicyInactive,
        AgentFrozen,
        PolicyExpired,
        MerchantNotAllowed,
        InvalidAmount,
        MaxPerTxExceeded,
        DailyLimitExceeded,
        InvalidInvoiceId,
        InvoiceAlreadyPaid,
        InvalidValidityWindow,
        PaymentNotYetValid,
        PaymentExpired
    }

    // -------------------------------------------------------------------------
    // Structs
    // -------------------------------------------------------------------------

    struct AgentPolicy {
        uint256 maxPerTx;
        uint256 dailyLimit;
        uint64 expiry;
        bool active;
        bool frozen;
    }

    struct PolicyView {
        uint256 maxPerTx;
        uint256 dailyLimit;
        uint256 rolling24hSpent;
        uint256 remainingDailyAllowance;
        uint64 expiry;
        uint64 policyNonce;
        bool active;
        bool frozen;
        bool ownerPaused;
    }

    struct PaymentIntent {
        address owner;
        address merchant;
        uint256 amount;
        bytes32 invoiceId;
        uint64 validAfter;
        uint64 validBefore;
    }

    struct CreateEscrowParams {
        address payer;
        address merchant;
        address arbiter;
        uint256[] milestoneAmounts;
        uint64 timeoutAt;
        bytes32 invoiceId;
        uint64 validAfter;
        uint64 validBefore;
        bool agentCanRelease;
    }

    struct Milestone {
        uint256 amount;
        bool released;
    }

    struct Escrow {
        address payer;
        address merchant;
        address arbiter;
        address initiatorAgent;
        uint64 createdAt;
        uint64 timeoutAt;
        uint256 totalAmount;
        uint256 releasedAmount;
        uint32 releasedCount;
        EscrowStatus status;
        bool agentCanRelease;
    }

    // -------------------------------------------------------------------------
    // Custom Errors
    // -------------------------------------------------------------------------

    error ZeroAddress();
    error InvalidPolicyLimits();
    error InvalidExpiry();
    error PolicyNotActive(address owner, address agent);
    error OwnerGloballyPaused(address owner);
    error AgentIsFrozen(address owner, address agent);
    error PolicyExpired(uint64 expiry, uint256 currentTime);
    error MerchantNotAllowed(address owner, address agent, address merchant);
    error InvalidAmount();
    error MaxPerTxExceeded(uint256 amount, uint256 maxPerTx);
    error DailyLimitExceeded(uint256 attemptedTotal, uint256 dailyLimit);
    error InvalidInvoiceId();
    error InvoiceAlreadyPaid(address owner, bytes32 invoiceId);
    error InvalidValidityWindow();
    error PaymentNotYetValid(uint64 validAfter, uint256 currentTime);
    error PaymentExpired(uint64 validBefore, uint256 currentTime);
    error InvalidBatchLength();
    error InvalidMilestones();
    error InvalidTimeout();
    error InvalidArbiter();
    error InvalidMerchant();
    error EscrowNotFound(uint256 escrowId);
    error EscrowNotActive(uint256 escrowId, EscrowStatus status);
    error EscrowNotDisputed(uint256 escrowId, EscrowStatus status);
    error EscrowNotRefundable(uint256 escrowId);
    error UnauthorizedCaller(address caller);
    error InvalidMilestoneIndex(uint256 escrowId, uint256 milestoneIndex);
    error MilestoneAlreadyReleased(uint256 escrowId, uint256 milestoneIndex);
    error TimeoutNotReached(uint256 availableAt, uint256 currentTime);
    error InvalidBps(uint16 merchantBps);
    error NoRemainingEscrowBalance(uint256 escrowId);

    // -------------------------------------------------------------------------
    // Events
    // -------------------------------------------------------------------------

    event AgentPolicyConfigured(
        address indexed owner,
        address indexed agent,
        uint256 maxPerTx,
        uint256 dailyLimit,
        uint64 expiry,
        uint64 policyNonce
    );

    event MerchantAllowlistUpdated(
        address indexed owner, address indexed agent, address indexed merchant, bool allowed
    );

    event AgentFrozen(address indexed owner, address indexed agent);
    event AgentUnfrozen(address indexed owner, address indexed agent);
    event AgentRevoked(address indexed owner, address indexed agent, uint64 newPolicyNonce);
    event OwnerGlobalPauseUpdated(address indexed owner, bool paused);

    event PaymentExecuted(
        address indexed owner,
        address indexed agent,
        address indexed merchant,
        uint256 amount,
        bytes32 invoiceId,
        uint256 newRolling24hSpent
    );

    event BatchPaymentsExecuted(address indexed agent, uint256 count, uint256 totalAmount);

    event EscrowCreated(
        uint256 indexed escrowId,
        address indexed payer,
        address indexed merchant,
        address arbiter,
        address initiatorAgent,
        uint256 totalAmount,
        uint256 milestoneCount,
        uint64 timeoutAt,
        bytes32 invoiceId
    );

    event MilestoneReleased(
        uint256 indexed escrowId,
        uint256 indexed milestoneIndex,
        address indexed merchant,
        uint256 amount,
        address releasedBy
    );

    event EscrowCompleted(uint256 indexed escrowId);
    event EscrowDisputed(uint256 indexed escrowId, address indexed disputedBy, string reason);

    event DisputeResolved(
        uint256 indexed escrowId,
        address indexed arbiter,
        uint16 merchantBps,
        uint256 merchantAmount,
        uint256 payerAmount
    );

    event EscrowRefunded(uint256 indexed escrowId, address indexed payer, uint256 amount);
}
