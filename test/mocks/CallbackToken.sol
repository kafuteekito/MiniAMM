// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @notice Receiver hook, in the spirit of ERC-777 `tokensReceived`.
interface ITokenReceiver {
    function onTokenReceived(address from, uint256 amount) external;
}

/// @notice ERC20 that calls `onTokenReceived` on a registered recipient after every transfer to it.
///         This is how ERC-777 style tokens hand control to the receiver in the middle of someone else's function.
contract CallbackToken is ERC20 {
    mapping(address => bool) public hookEnabled;

    constructor() ERC20("Callback Token", "CBT") {}

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }

    /// @notice A receiver opts in to the hook (like registering in the ERC-1820 registry).
    function registerHook() external {
        hookEnabled[msg.sender] = true;
    }

    function _update(address from, address to, uint256 value) internal override {
        super._update(from, to, value);
        if (to != address(0) && hookEnabled[to]) {
            ITokenReceiver(to).onTokenReceived(from, value);
        }
    }
}
