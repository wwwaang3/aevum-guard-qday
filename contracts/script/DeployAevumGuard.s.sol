// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console2} from "forge-std/Script.sol";
import {AevumGuard} from "../src/AevumGuard.sol";

/// @title DeployAevumGuard
/// @notice Deploys AevumGuard wired to QDay Aevum Testnet's live tUSD8 stablecoin by default.
/// @dev Override token via AEVUM_TOKEN_ADDRESS env var if deploying on another network.
contract DeployAevumGuard is Script {
    address public constant QDAY_TESTNET_TUSD8 = 0x456569838f1d43009A91ebA4263147Afd7233483;

    function run() external returns (AevumGuard guard) {
        address tokenAddress = vm.envOr("AEVUM_TOKEN_ADDRESS", QDAY_TESTNET_TUSD8);

        vm.startBroadcast();
        guard = new AevumGuard(tokenAddress);
        vm.stopBroadcast();

        console2.log("AevumGuard deployed at:", address(guard));
        console2.log("Guarded token (tUSD8):", address(guard.token()));
        console2.log("Chain ID:", block.chainid);
    }
}
