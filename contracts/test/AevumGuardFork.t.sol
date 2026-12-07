// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {AevumGuard} from "../src/AevumGuard.sol";
import {IAevumGuard} from "../src/interfaces/IAevumGuard.sol";

/// @title AevumGuardForkTest
/// @notice Read-only QDay Aevum Testnet fork tests verifying live tUSD8 compatibility
///         at 0x456569838f1d43009A91ebA4263147Afd7233483 without broadcasting any live txs.
contract AevumGuardForkTest is Test {
    string public constant QDAY_TESTNET_RPC = "https://rpc-test.qday.info";
    address public constant LIVE_TUSD8 = 0x456569838f1d43009A91ebA4263147Afd7233483;

    IERC20Metadata internal tusd8;
    AevumGuard internal guard;

    address internal payer = makeAddr("qdayForkPayer");
    address internal agent = makeAddr("qdayForkAgent");
    address internal merchant = makeAddr("qdayForkMerchant");
    address internal arbiter = makeAddr("qdayForkArbiter");

    function setUp() public {
        if (block.chainid != 44005) {
            vm.createSelectFork(QDAY_TESTNET_RPC);
        }
        tusd8 = IERC20Metadata(LIVE_TUSD8);
        guard = new AevumGuard(LIVE_TUSD8);

        deal(LIVE_TUSD8, payer, 5_000e6);
        vm.prank(payer);
        tusd8.approve(address(guard), type(uint256).max);
    }

    function testFork_LiveTUSD8MetadataAndChainId() public view {
        assertEq(block.chainid, 44005);
        assertEq(tusd8.symbol(), "tUSD8");
        assertEq(tusd8.name(), "tUSD8");
        assertEq(tusd8.decimals(), 6);
        assertGt(tusd8.totalSupply(), 0);
        assertEq(address(guard.token()), LIVE_TUSD8);
    }

    function testFork_LiveTUSD8GuardedPaymentAndBatchSettlement() public {
        address[] memory allowlist = new address[](1);
        allowlist[0] = merchant;

        vm.prank(payer);
        guard.configureAgentPolicy(
            agent, 400e6, 1_000e6, uint64(block.timestamp + 7 days), allowlist
        );

        bytes32 inv1 = guard.computeInvoiceId(
            payer,
            agent,
            merchant,
            250e6,
            uint64(block.timestamp),
            uint64(block.timestamp + 1 hours),
            keccak256("fork-batch-1")
        );
        bytes32 inv2 = guard.computeInvoiceId(
            payer,
            agent,
            merchant,
            350e6,
            uint64(block.timestamp),
            uint64(block.timestamp + 1 hours),
            keccak256("fork-batch-2")
        );

        IAevumGuard.PaymentIntent[] memory intents = new IAevumGuard.PaymentIntent[](2);
        intents[0] = IAevumGuard.PaymentIntent({
            owner: payer,
            merchant: merchant,
            amount: 250e6,
            invoiceId: inv1,
            validAfter: uint64(block.timestamp),
            validBefore: uint64(block.timestamp + 1 hours)
        });
        intents[1] = IAevumGuard.PaymentIntent({
            owner: payer,
            merchant: merchant,
            amount: 350e6,
            invoiceId: inv2,
            validAfter: uint64(block.timestamp),
            validBefore: uint64(block.timestamp + 1 hours)
        });

        vm.prank(agent);
        guard.executeBatchPayments(intents);

        assertEq(tusd8.balanceOf(merchant), 600e6);
        assertEq(tusd8.balanceOf(payer), 4_400e6);
        assertEq(guard.rolling24hSpent(payer, agent), 600e6);
        assertEq(tusd8.balanceOf(address(guard)), 0);
    }

    function testFork_LiveTUSD8MilestoneEscrowAndDispute() public {
        uint256[] memory milestones = new uint256[](2);
        milestones[0] = 300e6;
        milestones[1] = 700e6;

        vm.prank(payer);
        uint256 escrowId = guard.createEscrow(
            IAevumGuard.CreateEscrowParams({
                payer: payer,
                merchant: merchant,
                arbiter: arbiter,
                milestoneAmounts: milestones,
                timeoutAt: uint64(block.timestamp + 3 days),
                invoiceId: keccak256("fork-escrow-1"),
                validAfter: 0,
                validBefore: 0,
                agentCanRelease: false
            })
        );

        assertEq(tusd8.balanceOf(address(guard)), 1_000e6);
        assertEq(guard.totalEscrowedBalance(), 1_000e6);

        vm.prank(payer);
        guard.releaseMilestone(escrowId, 0);
        assertEq(tusd8.balanceOf(merchant), 300e6);

        vm.prank(payer);
        guard.disputeEscrow(escrowId, "Milestone 2 quality audit");

        vm.prank(arbiter);
        guard.resolveDispute(escrowId, 5_000);

        assertEq(tusd8.balanceOf(merchant), 650e6);
        assertEq(tusd8.balanceOf(payer), 4_350e6);
        assertEq(tusd8.balanceOf(address(guard)), 0);
        assertEq(guard.totalEscrowedBalance(), 0);
    }
}
