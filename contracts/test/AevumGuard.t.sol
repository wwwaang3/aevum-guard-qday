// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {AevumGuard} from "../src/AevumGuard.sol";
import {IAevumGuard} from "../src/interfaces/IAevumGuard.sol";
import {MocktUSD8, ReentrantMocktUSD8} from "./mocks/MocktUSD8.sol";

contract AevumGuardTest is Test {
    MocktUSD8 internal tusd8;
    AevumGuard internal guard;

    address internal owner = makeAddr("owner");
    address internal agent = makeAddr("agent");
    address internal agent2 = makeAddr("agent2");
    address internal merchantA = makeAddr("merchantA");
    address internal merchantB = makeAddr("merchantB");
    address internal rogueMerchant = makeAddr("rogueMerchant");
    address internal arbiter = makeAddr("arbiter");
    address internal stranger = makeAddr("stranger");

    uint256 internal constant INITIAL_OWNER_BAL = 100_000e6;
    uint256 internal constant MAX_PER_TX = 500e6;
    uint256 internal constant DAILY_LIMIT = 1_500e6;

    function setUp() public {
        vm.warp(1_765_000_000); // Realistic Dec 2025/2026 epoch

        tusd8 = new MocktUSD8();
        guard = new AevumGuard(address(tusd8));

        tusd8.mint(owner, INITIAL_OWNER_BAL);
        vm.prank(owner);
        tusd8.approve(address(guard), type(uint256).max);
    }

    function _configureDefaultPolicy() internal {
        address[] memory merchants = new address[](2);
        merchants[0] = merchantA;
        merchants[1] = merchantB;

        vm.prank(owner);
        guard.configureAgentPolicy(
            agent, MAX_PER_TX, DAILY_LIMIT, uint64(block.timestamp + 30 days), merchants
        );
    }

    function _intent(address merchant_, uint256 amount_, bytes32 salt)
        internal
        view
        returns (IAevumGuard.PaymentIntent memory intent)
    {
        uint64 validAfter = uint64(block.timestamp);
        uint64 validBefore = uint64(block.timestamp + 1 hours);
        bytes32 invoiceId =
            guard.computeInvoiceId(owner, agent, merchant_, amount_, validAfter, validBefore, salt);

        intent = IAevumGuard.PaymentIntent({
            owner: owner,
            merchant: merchant_,
            amount: amount_,
            invoiceId: invoiceId,
            validAfter: validAfter,
            validBefore: validBefore
        });
    }

    // -------------------------------------------------------------------------
    // Constructor & Policy Configuration
    // -------------------------------------------------------------------------

    function test_ConstructorRevertsOnZeroToken() public {
        vm.expectRevert(IAevumGuard.ZeroAddress.selector);
        new AevumGuard(address(0));
    }

    function test_ConfigurePolicyAndViews() public {
        _configureDefaultPolicy();

        IAevumGuard.PolicyView memory pv = guard.getAgentPolicy(owner, agent);
        assertEq(pv.maxPerTx, MAX_PER_TX);
        assertEq(pv.dailyLimit, DAILY_LIMIT);
        assertEq(pv.rolling24hSpent, 0);
        assertEq(pv.remainingDailyAllowance, DAILY_LIMIT);
        assertEq(pv.expiry, uint64(block.timestamp + 30 days));
        assertEq(pv.policyNonce, 0);
        assertTrue(pv.active);
        assertFalse(pv.frozen);
        assertFalse(pv.ownerPaused);
        assertTrue(guard.isMerchantAllowed(owner, agent, merchantA));
        assertTrue(guard.isMerchantAllowed(owner, agent, merchantB));
        assertFalse(guard.isMerchantAllowed(owner, agent, rogueMerchant));
    }

    function test_ConfigurePolicyValidationErrors() public {
        address[] memory empty = new address[](0);

        vm.startPrank(owner);
        vm.expectRevert(IAevumGuard.ZeroAddress.selector);
        guard.configureAgentPolicy(address(0), 100e6, 200e6, 0, empty);

        vm.expectRevert(IAevumGuard.InvalidPolicyLimits.selector);
        guard.configureAgentPolicy(agent, 0, 200e6, 0, empty);

        vm.expectRevert(IAevumGuard.InvalidPolicyLimits.selector);
        guard.configureAgentPolicy(agent, 300e6, 200e6, 0, empty);

        vm.expectRevert(IAevumGuard.InvalidExpiry.selector);
        guard.configureAgentPolicy(agent, 100e6, 200e6, uint64(block.timestamp), empty);
        vm.stopPrank();
    }

    function test_SetMerchantAllowlistBatch() public {
        _configureDefaultPolicy();

        address[] memory batch = new address[](1);
        batch[0] = rogueMerchant;

        vm.prank(owner);
        guard.setMerchantAllowlistBatch(agent, batch, true);
        assertTrue(guard.isMerchantAllowed(owner, agent, rogueMerchant));

        vm.prank(owner);
        guard.setMerchantAllowlist(agent, rogueMerchant, false);
        assertFalse(guard.isMerchantAllowed(owner, agent, rogueMerchant));
    }

    // -------------------------------------------------------------------------
    // Direct Guarded Payments, Limits & Rolling 24h Window
    // -------------------------------------------------------------------------

    function test_ExecutePaymentNonCustodialDirectTransfer() public {
        _configureDefaultPolicy();
        IAevumGuard.PaymentIntent memory intent = _intent(merchantA, 250e6, keccak256("inv-1"));

        (bool ok, IAevumGuard.PolicyCheckStatus status,,) = guard.previewPaymentCheck(agent, intent);
        assertTrue(ok);
        assertEq(uint8(status), uint8(IAevumGuard.PolicyCheckStatus.Valid));

        vm.prank(agent);
        guard.executePayment(intent);

        assertEq(tusd8.balanceOf(owner), INITIAL_OWNER_BAL - 250e6);
        assertEq(tusd8.balanceOf(merchantA), 250e6);
        assertEq(tusd8.balanceOf(address(guard)), 0);
        assertEq(guard.rolling24hSpent(owner, agent), 250e6);
        assertTrue(guard.usedInvoices(owner, intent.invoiceId));
    }

    function test_EnforcesMaxPerTxAndMerchantAllowlist() public {
        _configureDefaultPolicy();

        IAevumGuard.PaymentIntent memory tooBig = _intent(merchantA, MAX_PER_TX + 1, keccak256("big"));
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(IAevumGuard.MaxPerTxExceeded.selector, MAX_PER_TX + 1, MAX_PER_TX)
        );
        guard.executePayment(tooBig);

        IAevumGuard.PaymentIntent memory disallowed = _intent(rogueMerchant, 100e6, keccak256("rogue"));
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAevumGuard.MerchantNotAllowed.selector, owner, agent, rogueMerchant
            )
        );
        guard.executePayment(disallowed);
    }

    function test_Rolling24hSlidingWindowPreventsBoundaryBurstAttack() public {
        address[] memory merchants = new address[](1);
        merchants[0] = merchantA;

        vm.prank(owner);
        guard.configureAgentPolicy(agent, 1_000e6, 1_000e6, 0, merchants);

        // Align cleanly to hour boundary + 60s
        uint256 base = ((block.timestamp / 1 hours) + 1) * 1 hours + 60;
        vm.warp(base);

        // Spend 1 tUSD8 in hour 0
        IAevumGuard.PaymentIntent memory i0 = _intent(merchantA, 1e6, keccak256("h0"));
        vm.prank(agent);
        guard.executePayment(i0);

        // Spend 999 tUSD8 in hour 23
        vm.warp(base + 23 hours);
        IAevumGuard.PaymentIntent memory i23 = _intent(merchantA, 999e6, keccak256("h23"));
        vm.prank(agent);
        guard.executePayment(i23);
        assertEq(guard.rolling24hSpent(owner, agent), 1_000e6);

        // Advance to hour 24: only hour 0's 1 tUSD8 drops off; hour 23's 999 tUSD8 MUST still count!
        vm.warp(base + 24 hours);
        assertEq(guard.rolling24hSpent(owner, agent), 999e6);

        IAevumGuard.PaymentIntent memory burst = _intent(merchantA, 2e6, keccak256("burst"));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.DailyLimitExceeded.selector, 1_001e6, 1_000e6));
        guard.executePayment(burst);

        // Exact remaining 1 tUSD8 succeeds
        IAevumGuard.PaymentIntent memory i24 = _intent(merchantA, 1e6, keccak256("exact-1"));
        vm.prank(agent);
        guard.executePayment(i24);
        assertEq(guard.rolling24hSpent(owner, agent), 1_000e6);

        // Advance past hour 47 (24h after hour 23): full 1,000 tUSD8 limit restored except the 1 tUSD8 at h24
        vm.warp(base + 47 hours);
        assertEq(guard.rolling24hSpent(owner, agent), 1e6);

        vm.warp(base + 48 hours);
        assertEq(guard.rolling24hSpent(owner, agent), 0);
    }

    // -------------------------------------------------------------------------
    // Circuit Breakers: Freeze, Unfreeze, Revoke, Expiry, Global Pause
    // -------------------------------------------------------------------------

    function test_FreezeUnfreezeAndGlobalPause() public {
        _configureDefaultPolicy();
        IAevumGuard.PaymentIntent memory intent1 = _intent(merchantA, 100e6, keccak256("f1"));

        vm.prank(owner);
        guard.freezeAgent(agent);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.AgentIsFrozen.selector, owner, agent));
        guard.executePayment(intent1);

        // Re-configuring policy does NOT silently unfreeze an agent
        address[] memory merchants = new address[](1);
        merchants[0] = merchantA;
        vm.prank(owner);
        guard.configureAgentPolicy(agent, MAX_PER_TX, DAILY_LIMIT, 0, merchants);
        assertTrue(guard.getAgentPolicy(owner, agent).frozen);

        // Explicit unfreeze restores operations
        vm.prank(owner);
        guard.unfreezeAgent(agent);

        vm.prank(owner);
        guard.setOwnerGlobalPause(true);

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.OwnerGloballyPaused.selector, owner));
        guard.executePayment(intent1);

        vm.prank(owner);
        guard.setOwnerGlobalPause(false);

        vm.prank(agent);
        guard.executePayment(intent1);
        assertEq(tusd8.balanceOf(merchantA), 100e6);
    }

    function test_RevokeAgentInvalidatesOldAllowlistWhilePreservingRollingSpend() public {
        _configureDefaultPolicy();

        IAevumGuard.PaymentIntent memory preIntent = _intent(merchantA, 400e6, keccak256("pre-revoke"));
        vm.prank(agent);
        guard.executePayment(preIntent);

        vm.prank(owner);
        guard.revokeAgent(agent);

        assertFalse(guard.getAgentPolicy(owner, agent).active);
        assertFalse(guard.isMerchantAllowed(owner, agent, merchantA));

        // Re-onboard same agent address with ONLY merchantB
        address[] memory newMerchants = new address[](1);
        newMerchants[0] = merchantB;
        vm.prank(owner);
        guard.configureAgentPolicy(agent, MAX_PER_TX, 600e6, 0, newMerchants);

        assertEq(guard.getAgentPolicy(owner, agent).policyNonce, 1);
        // Old merchantA MUST remain disallowed
        assertFalse(guard.isMerchantAllowed(owner, agent, merchantA));
        assertTrue(guard.isMerchantAllowed(owner, agent, merchantB));
        // Rolling 24h spend (400 tUSD8) MUST persist across revocation
        assertEq(guard.rolling24hSpent(owner, agent), 400e6);

        IAevumGuard.PaymentIntent memory postOver =
            _intent(merchantB, 300e6, keccak256("post-revoke-over"));
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.DailyLimitExceeded.selector, 700e6, 600e6));
        guard.executePayment(postOver);
    }

    function test_PolicyExpiryEnforced() public {
        _configureDefaultPolicy();
        IAevumGuard.PaymentIntent memory intent = _intent(merchantA, 50e6, keccak256("exp"));

        vm.warp(block.timestamp + 31 days);
        // Extend intent validity so policy expiry triggers specifically
        intent.validBefore = uint64(block.timestamp + 1 hours);

        vm.prank(agent);
        vm.expectRevert(); // PolicyExpired
        guard.executePayment(intent);
    }

    // -------------------------------------------------------------------------
    // Replay Protection, Bounded Validity & Batch Settlement
    // -------------------------------------------------------------------------

    function test_ReplayProtectionAndBoundedValidity() public {
        _configureDefaultPolicy();
        uint64 t0 = uint64(block.timestamp);

        IAevumGuard.PaymentIntent memory futureIntent = IAevumGuard.PaymentIntent({
            owner: owner,
            merchant: merchantA,
            amount: 100e6,
            invoiceId: keccak256("future"),
            validAfter: t0 + 600,
            validBefore: t0 + 1200
        });

        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(IAevumGuard.PaymentNotYetValid.selector, t0 + 600, t0)
        );
        guard.executePayment(futureIntent);

        vm.warp(t0 + 600);
        vm.prank(agent);
        guard.executePayment(futureIntent);

        // Exact replay must fail
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(IAevumGuard.InvoiceAlreadyPaid.selector, owner, keccak256("future"))
        );
        guard.executePayment(futureIntent);

        // Expired validity window must fail
        IAevumGuard.PaymentIntent memory stale = IAevumGuard.PaymentIntent({
            owner: owner,
            merchant: merchantA,
            amount: 100e6,
            invoiceId: keccak256("stale"),
            validAfter: t0,
            validBefore: t0 + 500
        });
        vm.prank(agent);
        vm.expectRevert(
            abi.encodeWithSelector(IAevumGuard.PaymentExpired.selector, t0 + 500, t0 + 600)
        );
        guard.executePayment(stale);
    }

    function test_ExecuteBatchPaymentsAndAtomicRevert() public {
        _configureDefaultPolicy();

        IAevumGuard.PaymentIntent[] memory intents = new IAevumGuard.PaymentIntent[](3);
        intents[0] = _intent(merchantA, 400e6, keccak256("b1"));
        intents[1] = _intent(merchantB, 500e6, keccak256("b2"));
        intents[2] = _intent(merchantA, 400e6, keccak256("b3"));

        vm.prank(agent);
        guard.executeBatchPayments(intents);

        assertEq(tusd8.balanceOf(merchantA), 800e6);
        assertEq(tusd8.balanceOf(merchantB), 500e6);
        assertEq(guard.rolling24hSpent(owner, agent), 1_300e6);

        // Next batch of 300e6 exceeds daily limit of 1_500e6 -> entire batch reverts atomically
        IAevumGuard.PaymentIntent[] memory overBatch = new IAevumGuard.PaymentIntent[](2);
        overBatch[0] = _intent(merchantA, 150e6, keccak256("b4"));
        overBatch[1] = _intent(merchantB, 150e6, keccak256("b5")); // 1300 + 150 + 150 = 1600 > 1500

        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.DailyLimitExceeded.selector, 1_600e6, DAILY_LIMIT));
        guard.executeBatchPayments(overBatch);

        // Balances and usedInvoices must remain untouched after atomic revert
        assertEq(tusd8.balanceOf(merchantA), 800e6);
        assertFalse(guard.usedInvoices(owner, overBatch[0].invoiceId));
    }

    // -------------------------------------------------------------------------
    // Programmable Milestone Escrow
    // -------------------------------------------------------------------------

    function test_MilestoneEscrowFullLifecycle() public {
        uint256[] memory milestones = new uint256[](3);
        milestones[0] = 300e6;
        milestones[1] = 500e6;
        milestones[2] = 200e6;

        vm.prank(owner);
        uint256 escrowId = guard.createEscrow(
            IAevumGuard.CreateEscrowParams({
                payer: owner,
                merchant: merchantA,
                arbiter: arbiter,
                milestoneAmounts: milestones,
                timeoutAt: uint64(block.timestamp + 7 days),
                invoiceId: keccak256("escrow-1"),
                validAfter: 0,
                validBefore: 0,
                agentCanRelease: false
            })
        );

        assertEq(tusd8.balanceOf(address(guard)), 1_000e6);
        assertEq(guard.totalEscrowedBalance(), 1_000e6);

        vm.prank(owner);
        guard.releaseMilestone(escrowId, 0);
        assertEq(tusd8.balanceOf(merchantA), 300e6);
        assertEq(guard.totalEscrowedBalance(), 700e6);

        // Double release rejected
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.MilestoneAlreadyReleased.selector, escrowId, 0));
        guard.releaseMilestone(escrowId, 0);

        // Release remaining milestones (out-of-order works cleanly)
        vm.prank(owner);
        guard.releaseMilestone(escrowId, 2);
        vm.prank(owner);
        guard.releaseMilestone(escrowId, 1);

        (IAevumGuard.Escrow memory esc,) = guard.getEscrow(escrowId);
        assertEq(uint8(esc.status), uint8(IAevumGuard.EscrowStatus.Completed));
        assertEq(esc.releasedAmount, 1_000e6);
        assertEq(guard.totalEscrowedBalance(), 0);
        assertEq(tusd8.balanceOf(address(guard)), 0);
        assertEq(tusd8.balanceOf(merchantA), 1_000e6);
    }

    function test_AgentInitiatedEscrowRespectsPolicyAndDisputeResolution() public {
        _configureDefaultPolicy();

        uint256[] memory milestones = new uint256[](2);
        milestones[0] = 200e6;
        milestones[1] = 200e6;

        vm.prank(agent);
        uint256 escrowId = guard.createEscrow(
            IAevumGuard.CreateEscrowParams({
                payer: owner,
                merchant: merchantA,
                arbiter: arbiter,
                milestoneAmounts: milestones,
                timeoutAt: uint64(block.timestamp + 3 days),
                invoiceId: keccak256("agent-escrow-1"),
                validAfter: uint64(block.timestamp),
                validBefore: uint64(block.timestamp + 1 hours),
                agentCanRelease: true
            })
        );

        // Consumes 400 tUSD8 from agent's rolling 24h limit
        assertEq(guard.rolling24hSpent(owner, agent), 400e6);

        // Agent releases milestone 0
        vm.prank(agent);
        guard.releaseMilestone(escrowId, 0);
        assertEq(tusd8.balanceOf(merchantA), 200e6);

        // Merchant disputes before milestone 1
        vm.prank(merchantA);
        guard.disputeEscrow(escrowId, "Scope mismatch on milestone 2");

        // Release is blocked while disputed
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAevumGuard.EscrowNotActive.selector, escrowId, IAevumGuard.EscrowStatus.Disputed
            )
        );
        guard.releaseMilestone(escrowId, 1);

        // Stranger cannot resolve dispute
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.UnauthorizedCaller.selector, stranger));
        guard.resolveDispute(escrowId, 5_000);

        // Arbiter splits remaining 200 tUSD8: 75% to merchant (150), 25% to payer (50)
        uint256 ownerBefore = tusd8.balanceOf(owner);
        vm.prank(arbiter);
        guard.resolveDispute(escrowId, 7_500);

        assertEq(tusd8.balanceOf(merchantA), 350e6);
        assertEq(tusd8.balanceOf(owner), ownerBefore + 50e6);
        assertEq(guard.totalEscrowedBalance(), 0);
        assertEq(tusd8.balanceOf(address(guard)), 0);
    }

    function test_EscrowRefundAfterTimeoutAndDisputeGracePeriod() public {
        uint256[] memory milestones = new uint256[](1);
        milestones[0] = 600e6;
        uint64 timeoutAt = uint64(block.timestamp + 2 days);

        vm.prank(owner);
        uint256 escrowId = guard.createEscrow(
            IAevumGuard.CreateEscrowParams({
                payer: owner,
                merchant: merchantA,
                arbiter: arbiter,
                milestoneAmounts: milestones,
                timeoutAt: timeoutAt,
                invoiceId: keccak256("timeout-escrow"),
                validAfter: 0,
                validBefore: 0,
                agentCanRelease: false
            })
        );

        vm.expectRevert(
            abi.encodeWithSelector(IAevumGuard.TimeoutNotReached.selector, timeoutAt, block.timestamp)
        );
        guard.refundAfterTimeout(escrowId);

        vm.warp(timeoutAt);
        uint256 ownerBefore = tusd8.balanceOf(owner);
        guard.refundAfterTimeout(escrowId);
        assertEq(tusd8.balanceOf(owner), ownerBefore + 600e6);
        assertEq(guard.totalEscrowedBalance(), 0);

        // Double refund fails
        vm.expectRevert(abi.encodeWithSelector(IAevumGuard.EscrowNotRefundable.selector, escrowId));
        guard.refundAfterTimeout(escrowId);

        // Now verify Disputed escrow with arbiter honors 7-day DISPUTE_GRACE_PERIOD
        vm.prank(owner);
        uint256 disputedEscrowId = guard.createEscrow(
            IAevumGuard.CreateEscrowParams({
                payer: owner,
                merchant: merchantA,
                arbiter: arbiter,
                milestoneAmounts: milestones,
                timeoutAt: uint64(block.timestamp + 2 days),
                invoiceId: keccak256("timeout-disputed"),
                validAfter: 0,
                validBefore: 0,
                agentCanRelease: false
            })
        );

        vm.prank(owner);
        guard.disputeEscrow(disputedEscrowId, "Unresponsive vendor");

        uint256 t2 = block.timestamp + 2 days;
        vm.warp(t2);
        vm.expectRevert(
            abi.encodeWithSelector(
                IAevumGuard.TimeoutNotReached.selector, t2 + guard.DISPUTE_GRACE_PERIOD(), t2
            )
        );
        guard.refundAfterTimeout(disputedEscrowId);

        vm.warp(t2 + guard.DISPUTE_GRACE_PERIOD());
        guard.refundAfterTimeout(disputedEscrowId);
        assertEq(guard.totalEscrowedBalance(), 0);
    }

    // -------------------------------------------------------------------------
    // Reentrancy Protection
    // -------------------------------------------------------------------------

    function test_ReentrancyGuardBlocksReentrantExecution() public {
        ReentrantMocktUSD8 reentrantToken = new ReentrantMocktUSD8();
        AevumGuard reentrantGuard = new AevumGuard(address(reentrantToken));

        reentrantToken.mint(owner, 10_000e6);
        vm.prank(owner);
        reentrantToken.approve(address(reentrantGuard), type(uint256).max);

        address[] memory merchants = new address[](1);
        merchants[0] = merchantA;
        vm.prank(owner);
        reentrantGuard.configureAgentPolicy(agent, 500e6, 1_500e6, 0, merchants);

        IAevumGuard.PaymentIntent memory secondIntent = IAevumGuard.PaymentIntent({
            owner: owner,
            merchant: merchantA,
            amount: 100e6,
            invoiceId: keccak256("reenter-2"),
            validAfter: uint64(block.timestamp),
            validBefore: uint64(block.timestamp + 1 hours)
        });

        reentrantToken.armReentrancy(
            address(reentrantGuard), abi.encodeCall(AevumGuard.executePayment, (secondIntent))
        );

        IAevumGuard.PaymentIntent memory firstIntent = IAevumGuard.PaymentIntent({
            owner: owner,
            merchant: merchantA,
            amount: 100e6,
            invoiceId: keccak256("reenter-1"),
            validAfter: uint64(block.timestamp),
            validBefore: uint64(block.timestamp + 1 hours)
        });

        vm.prank(agent);
        reentrantGuard.executePayment(firstIntent);

        assertTrue(reentrantToken.reenterAttempted());
        assertFalse(reentrantToken.reenterSucceeded());
        assertEq(reentrantToken.balanceOf(merchantA), 100e6);
    }

    // -------------------------------------------------------------------------
    // Fuzz Tests
    // -------------------------------------------------------------------------

    function testFuzz_Rolling24hLimitNeverExceeded(
        uint256 maxPerTx,
        uint256 dailyLimit,
        uint256 a1,
        uint256 a2,
        uint64 dt
    ) public {
        maxPerTx = bound(maxPerTx, 1e6, 5_000e6);
        dailyLimit = bound(dailyLimit, maxPerTx, 20_000e6);
        a1 = bound(a1, 1, maxPerTx);
        a2 = bound(a2, 1, maxPerTx);
        dt = uint64(bound(dt, 0, 48 hours));

        address[] memory merchants = new address[](1);
        merchants[0] = merchantA;

        vm.prank(owner);
        guard.configureAgentPolicy(agent, maxPerTx, dailyLimit, 0, merchants);

        IAevumGuard.PaymentIntent memory intent1 = _intent(merchantA, a1, keccak256("fuzz-1"));
        vm.prank(agent);
        guard.executePayment(intent1);

        vm.warp(block.timestamp + dt);

        uint256 currentSpent = guard.rolling24hSpent(owner, agent);
        assertLe(currentSpent, dailyLimit);

        IAevumGuard.PaymentIntent memory intent2 = _intent(merchantA, a2, keccak256("fuzz-2"));
        if (currentSpent + a2 > dailyLimit) {
            vm.prank(agent);
            vm.expectRevert();
            guard.executePayment(intent2);
        } else {
            vm.prank(agent);
            guard.executePayment(intent2);
            assertEq(guard.rolling24hSpent(owner, agent), currentSpent + a2);
            assertLe(guard.rolling24hSpent(owner, agent), dailyLimit);
        }
    }

    function testFuzz_EscrowDisputeSplitConservesExactBalance(
        uint256 m1,
        uint256 m2,
        uint16 merchantBps
    ) public {
        m1 = bound(m1, 1, 20_000e6);
        m2 = bound(m2, 1, 20_000e6);
        merchantBps = uint16(bound(merchantBps, 0, 10_000));

        uint256[] memory ms = new uint256[](2);
        ms[0] = m1;
        ms[1] = m2;

        uint256 ownerBefore = tusd8.balanceOf(owner);
        uint256 merchantBefore = tusd8.balanceOf(merchantA);

        vm.prank(owner);
        uint256 escrowId = guard.createEscrow(
            IAevumGuard.CreateEscrowParams({
                payer: owner,
                merchant: merchantA,
                arbiter: arbiter,
                milestoneAmounts: ms,
                timeoutAt: uint64(block.timestamp + 5 days),
                invoiceId: keccak256(abi.encode(m1, m2, merchantBps)),
                validAfter: 0,
                validBefore: 0,
                agentCanRelease: false
            })
        );

        vm.prank(owner);
        guard.releaseMilestone(escrowId, 0);

        vm.prank(owner);
        guard.disputeEscrow(escrowId, "fuzz dispute");

        vm.prank(arbiter);
        guard.resolveDispute(escrowId, merchantBps);

        uint256 ownerAfter = tusd8.balanceOf(owner);
        uint256 merchantAfter = tusd8.balanceOf(merchantA);

        assertEq((ownerBefore - ownerAfter), (merchantAfter - merchantBefore));
        assertEq(guard.totalEscrowedBalance(), 0);
        assertEq(tusd8.balanceOf(address(guard)), 0);
    }
}
