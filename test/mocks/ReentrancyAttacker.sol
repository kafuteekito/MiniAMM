// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {MiniAMM} from "../../src/MiniAMM.sol";
import {CallbackToken, ITokenReceiver} from "./CallbackToken.sol";

/// @notice Tries to re-enter the pool from the token-received hook and buy again at the stale (pre-trade) price.
contract ReentrancyAttacker is ITokenReceiver {
    MiniAMM public immutable pool;
    IERC20 public immutable payToken; // the token the attacker pays with
    CallbackToken public immutable hookToken; // the token whose transfer triggers the callback

    /// @dev If true, the re-entrant call is wrapped in try/catch so the outer call can finish.
    bool public catchReentry;
    bool public attacking;
    bool public reentryAttempted;
    bool public reentrySucceeded;
    bytes public reentryRevertData;

    constructor(MiniAMM pool_, IERC20 payToken_, CallbackToken hookToken_) {
        pool = pool_;
        payToken = payToken_;
        hookToken = hookToken_;
        hookToken_.registerHook();
        payToken_.approve(address(pool_), type(uint256).max);
        IERC20(address(hookToken_)).approve(address(pool_), type(uint256).max);
        IERC20(address(pool_)).approve(address(pool_), type(uint256).max);
    }

    function setCatchReentry(bool value) external {
        catchReentry = value;
    }

    /// @notice Step 1: buy hookToken; the pool's transfer of hookToken hands control to `onTokenReceived`.
    function attackSwap(uint256 amountIn) external {
        attacking = true;
        _pendingSwapAmount = amountIn; // try the very same trade again at the old price
        pool.swap(payToken, amountIn, 0, address(this));
        attacking = false;
    }

    /// @notice Same idea, but the callback is triggered by removeLiquidity paying out hookToken.
    function attackRemove(uint256 shares, uint256 swapAmount) external {
        attacking = true;
        _pendingSwapAmount = swapAmount;
        pool.removeLiquidity(shares, 0, 0);
        attacking = false;
    }

    function addLiquidity(uint256 a, uint256 b) external {
        pool.addLiquidity(a, b, 0);
    }

    uint256 private _pendingSwapAmount;

    /// @notice Step 2: while the first call is still running, try to swap again.
    function onTokenReceived(address, uint256) external override {
        if (!attacking || msg.sender != address(hookToken)) return;
        attacking = false; // only one re-entry attempt
        reentryAttempted = true;
        uint256 amountIn = _pendingSwapAmount;
        if (catchReentry) {
            try pool.swap(payToken, amountIn, 0, address(this)) {
                reentrySucceeded = true;
            } catch (bytes memory reason) {
                reentryRevertData = reason;
            }
        } else {
            pool.swap(payToken, amountIn, 0, address(this));
            reentrySucceeded = true;
        }
    }
}
