// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice 6-decimal tUSD8 mock for deterministic local unit and invariant tests.
contract MocktUSD8 is ERC20 {
    constructor() ERC20("tUSD8", "tUSD8") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

/// @notice Adversarial ERC-20 that attempts a reentrant callback during transferFrom/transfer.
contract ReentrantMocktUSD8 is ERC20 {
    address public target;
    bytes public payload;
    bool public armed;
    bool public reenterAttempted;
    bool public reenterSucceeded;

    constructor() ERC20("tUSD8", "tUSD8") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    function armReentrancy(address target_, bytes calldata payload_) external {
        target = target_;
        payload = payload_;
        armed = true;
        reenterAttempted = false;
        reenterSucceeded = false;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        bool ok = super.transferFrom(from, to, value);
        _tryReenter();
        return ok;
    }

    function transfer(address to, uint256 value) public override returns (bool) {
        bool ok = super.transfer(to, value);
        _tryReenter();
        return ok;
    }

    function _tryReenter() private {
        if (!armed) return;
        armed = false;
        reenterAttempted = true;
        (bool success,) = target.call(payload);
        reenterSucceeded = success;
    }
}
