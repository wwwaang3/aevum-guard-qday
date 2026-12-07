// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {AevumGuard} from "../src/AevumGuard.sol";
import {IAevumGuard} from "../src/interfaces/IAevumGuard.sol";
import {MocktUSD8} from "./mocks/MocktUSD8.sol";

contract AevumGuardHandler is Test {
    AevumGuard public immutable guard;
    MocktUSD8 public immutable tusd8;

    address[] public owners;
    address[] public agents;
    address[] public merchants;
    address public immutable arbiter;

    uint256 public totalInitialSupply;
    uint256 public invoiceCounter;
    uint256[] public createdEscrows;

    constructor(
        AevumGuard guard_,
        MocktUSD8 tusd8_,
        address[] memory owners_,
        address[] memory agents_,
        address[] memory merchants_,
        address arbiter_,
        uint256 totalInitialSupply_
    ) {
        guard = guard_;
        tusd8 = tusd8_;
        owners = owners_;
        agents = agents_;
        merchants = merchants_;
        arbiter = arbiter_;
        totalInitialSupply = totalInitialSupply_;
    }

    function configurePolicy(uint256 ownerIdx, uint256 agentIdx, uint256 maxPerTx, uint256 dailyLimit)
        external
    {
        address owner = owners[ownerIdx % owners.length];
        address agent = agents[agentIdx % agents.length];
        maxPerTx = bound(maxPerTx, 1e6, 2_000e6);
        dailyLimit = bound(dailyLimit, maxPerTx, 10_000e6);

        address[] memory allowed = new address[](1);
        allowed[0] = merchants[ownerIdx % merchants.length];

        vm.prank(owner);
        guard.configureAgentPolicy(agent, maxPerTx, dailyLimit, uint64(block.timestamp + 14 days), allowed);
    }

    mapping(address => mapping(address => bool)) public spendLimitViolationObserved;

    function executePayment(uint256 ownerIdx, uint256 agentIdx, uint256 merchantIdx, uint256 amount)
        external
    {
        address owner = owners[ownerIdx % owners.length];
        address agent = agents[agentIdx % agents.length];
        address merchant = merchants[merchantIdx % merchants.length];
        amount = bound(amount, 1e6, 2_500e6);

        bytes32 inv = keccak256(abi.encode("inv", ++invoiceCounter));
        IAevumGuard.PaymentIntent memory intent = IAevumGuard.PaymentIntent({
            owner: owner,
            merchant: merchant,
            amount: amount,
            invoiceId: inv,
            validAfter: uint64(block.timestamp),
            validBefore: uint64(block.timestamp + 2 hours)
        });

        IAevumGuard.PolicyView memory beforePv = guard.getAgentPolicy(owner, agent);
        vm.prank(agent);
        try guard.executePayment(intent) {
            IAevumGuard.PolicyView memory afterPv = guard.getAgentPolicy(owner, agent);
            if (!beforePv.active || afterPv.rolling24hSpent > afterPv.dailyLimit) {
                spendLimitViolationObserved[owner][agent] = true;
            }
        } catch {}
    }

    function toggleFreeze(uint256 ownerIdx, uint256 agentIdx, bool freeze) external {
        address owner = owners[ownerIdx % owners.length];
        address agent = agents[agentIdx % agents.length];
        vm.prank(owner);
        if (freeze) {
            try guard.freezeAgent(agent) {} catch {}
        } else {
            try guard.unfreezeAgent(agent) {} catch {}
        }
    }

    function createOwnerEscrow(
        uint256 ownerIdx,
        uint256 merchantIdx,
        uint256 m0,
        uint256 m1
    ) external {
        address owner = owners[ownerIdx % owners.length];
        address merchant = merchants[merchantIdx % merchants.length];
        m0 = bound(m0, 1e6, 1_000e6);
        m1 = bound(m1, 1e6, 1_000e6);

        if (tusd8.balanceOf(owner) < m0 + m1) return;

        uint256[] memory ms = new uint256[](2);
        ms[0] = m0;
        ms[1] = m1;

        bytes32 inv = keccak256(abi.encode("escrow-inv", ++invoiceCounter));
        vm.prank(owner);
        try guard.createEscrow(
            IAevumGuard.CreateEscrowParams({
                payer: owner,
                merchant: merchant,
                arbiter: arbiter,
                milestoneAmounts: ms,
                timeoutAt: uint64(block.timestamp + 2 days),
                invoiceId: inv,
                validAfter: 0,
                validBefore: 0,
                agentCanRelease: false
            })
        ) returns (uint256 escrowId) {
            createdEscrows.push(escrowId);
        } catch {}
    }

    function releaseMilestone(uint256 escrowSeed, uint256 idx) external {
        if (createdEscrows.length == 0) return;
        uint256 escrowId = createdEscrows[escrowSeed % createdEscrows.length];
        (IAevumGuard.Escrow memory esc,) = guard.getEscrow(escrowId);
        vm.prank(esc.payer);
        try guard.releaseMilestone(escrowId, idx % 2) {} catch {}
    }

    function disputeAndResolve(uint256 escrowSeed, uint16 merchantBps) external {
        if (createdEscrows.length == 0) return;
        uint256 escrowId = createdEscrows[escrowSeed % createdEscrows.length];
        (IAevumGuard.Escrow memory esc,) = guard.getEscrow(escrowId);

        if (esc.status == IAevumGuard.EscrowStatus.Active) {
            vm.prank(esc.payer);
            try guard.disputeEscrow(escrowId, "handler dispute") {} catch {}
        } else if (esc.status == IAevumGuard.EscrowStatus.Disputed) {
            merchantBps = uint16(bound(merchantBps, 0, 10_000));
            vm.prank(arbiter);
            try guard.resolveDispute(escrowId, merchantBps) {} catch {}
        }
    }

    function refundEscrow(uint256 escrowSeed) external {
        if (createdEscrows.length == 0) return;
        uint256 escrowId = createdEscrows[escrowSeed % createdEscrows.length];
        try guard.refundAfterTimeout(escrowId) {} catch {}
    }

    function warpTime(uint256 deltaSeconds) external {
        deltaSeconds = bound(deltaSeconds, 1 minutes, 12 hours);
        vm.warp(block.timestamp + deltaSeconds);
    }
}

contract AevumGuardInvariantTest is StdInvariant, Test {
    MocktUSD8 internal tusd8;
    AevumGuard internal guard;
    AevumGuardHandler internal handler;

    address[] internal owners;
    address[] internal agents;
    address[] internal merchants;
    address internal arbiter = makeAddr("arbiter");

    uint256 internal constant PER_OWNER_MINT = 50_000e6;

    function setUp() public {
        vm.warp(1_765_000_000);
        tusd8 = new MocktUSD8();
        guard = new AevumGuard(address(tusd8));

        owners.push(makeAddr("owner1"));
        owners.push(makeAddr("owner2"));
        agents.push(makeAddr("agent1"));
        agents.push(makeAddr("agent2"));
        merchants.push(makeAddr("merchant1"));
        merchants.push(makeAddr("merchant2"));

        for (uint256 i = 0; i < owners.length; ++i) {
            tusd8.mint(owners[i], PER_OWNER_MINT);
            vm.prank(owners[i]);
            tusd8.approve(address(guard), type(uint256).max);

            address[] memory initMerchants = new address[](1);
            initMerchants[0] = merchants[0];
            vm.prank(owners[i]);
            guard.configureAgentPolicy(
                agents[0], 500e6, 2_000e6, uint64(block.timestamp + 30 days), initMerchants
            );
        }

        handler = new AevumGuardHandler(
            guard, tusd8, owners, agents, merchants, arbiter, PER_OWNER_MINT * owners.length
        );
        targetContract(address(handler));
    }

    function invariant_ConservationOfEscrowedFunds() public view {
        assertEq(tusd8.balanceOf(address(guard)), guard.totalEscrowedBalance());
    }

    function invariant_TotalTokenSupplyConserved() public view {
        uint256 total = tusd8.balanceOf(address(guard));
        for (uint256 i = 0; i < owners.length; ++i) {
            total += tusd8.balanceOf(owners[i]);
        }
        for (uint256 i = 0; i < merchants.length; ++i) {
            total += tusd8.balanceOf(merchants[i]);
        }
        assertEq(total, PER_OWNER_MINT * owners.length);
    }

    function invariant_Rolling24hNeverExceedsActiveDailyLimit() public view {
        for (uint256 i = 0; i < owners.length; ++i) {
            for (uint256 j = 0; j < agents.length; ++j) {
                assertFalse(handler.spendLimitViolationObserved(owners[i], agents[j]));
                IAevumGuard.PolicyView memory pv = guard.getAgentPolicy(owners[i], agents[j]);
                if (pv.active) {
                    assertLe(pv.remainingDailyAllowance, pv.dailyLimit);
                    if (pv.rolling24hSpent >= pv.dailyLimit) {
                        assertEq(pv.remainingDailyAllowance, 0);
                    }
                }
            }
        }
    }
}
