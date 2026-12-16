// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";
import {StdInvariant} from "forge-std/StdInvariant.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {AMMHandler} from "./handlers/AMMHandler.sol";

/// @notice Required invariant: after ANY sequence of swaps, reserveA * reserveB never decreases.
///         Only the two swap actions are fuzzed here, so k must stay >= its starting value at all times.
contract MiniAMMSwapInvariantTest is StdInvariant, Test {
    MiniAMM internal pool;
    AMMHandler internal handler;
    uint256 internal kStart;

    function setUp() public {
        MockERC20 a = new MockERC20("Token A", "TKA");
        MockERC20 b = new MockERC20("Token B", "TKB");
        pool = new MiniAMM(a, b);
        handler = new AMMHandler(pool, a, b);
        handler.seed(1_000_000e18, 4_000_000e18);
        kStart = pool.reserveA() * pool.reserveB();

        bytes4[] memory selectors = new bytes4[](2);
        selectors[0] = AMMHandler.swapAForB.selector;
        selectors[1] = AMMHandler.swapBForA.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function invariant_kNeverDecreasesAfterSwaps() public view {
        assertGe(pool.reserveA() * pool.reserveB(), kStart);
        assertFalse(handler.kDecreasedOnSwap());
    }

    function invariant_swapsMatchReferenceModel() public view {
        assertFalse(handler.mismatch());
        assertEq(pool.reserveA(), handler.modelReserveA());
        assertEq(pool.reserveB(), handler.modelReserveB());
    }
}

/// @notice Everything at once: deposits, withdrawals, swaps, donations, sync, skim — from several actors.
contract MiniAMMFullInvariantTest is StdInvariant, Test {
    MiniAMM internal pool;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;
    AMMHandler internal handler;

    function setUp() public {
        tokenA = new MockERC20("Token A", "TKA");
        tokenB = new MockERC20("Token B", "TKB");
        pool = new MiniAMM(tokenA, tokenB);
        handler = new AMMHandler(pool, tokenA, tokenB);
        // small numbers on purpose: rounding edge cases show up faster
        handler.seed(1_000_000, 4_000_000);

        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = AMMHandler.swapAForB.selector;
        selectors[1] = AMMHandler.swapBForA.selector;
        selectors[2] = AMMHandler.addLiquidity.selector;
        selectors[3] = AMMHandler.removeLiquidity.selector;
        selectors[4] = AMMHandler.donate.selector;
        selectors[5] = AMMHandler.sync.selector;
        selectors[6] = AMMHandler.skim.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// The pool agrees with the independent reference model down to the last wei.
    function invariant_poolMatchesReferenceModel() public view {
        assertFalse(handler.mismatch());
        assertEq(pool.reserveA(), handler.modelReserveA());
        assertEq(pool.reserveB(), handler.modelReserveB());
        assertEq(pool.totalSupply(), handler.modelSupply());
    }

    /// k never decreases on a swap (it only changes on deposits / withdrawals / sync).
    function invariant_kNeverDecreasesOnSwaps() public view {
        assertFalse(handler.kDecreasedOnSwap());
    }

    /// Rounding is always in favour of the pool: sqrt(k) / totalSupply (value of one share) never goes down.
    function invariant_shareValueNeverDecreases() public view {
        assertFalse(handler.shareValueDecreased());
    }

    /// The pool always holds at least what its books say (it can always pay everyone out).
    function invariant_poolIsSolvent() public view {
        assertGe(tokenA.balanceOf(address(pool)), pool.reserveA());
        assertGe(tokenB.balanceOf(address(pool)), pool.reserveB());
    }

    /// The 1000 locked shares never move, so the pool can never be emptied.
    function invariant_minimumLiquidityStaysLocked() public view {
        assertEq(pool.balanceOf(pool.DEAD()), pool.MINIMUM_LIQUIDITY());
        assertGe(pool.totalSupply(), pool.MINIMUM_LIQUIDITY());
        assertGt(pool.reserveA(), 0);
        assertGt(pool.reserveB(), 0);
    }

    /// LP-token bookkeeping: every share belongs to someone we know.
    function invariant_supplyEqualsSumOfBalances() public view {
        uint256 sum = pool.balanceOf(pool.DEAD());
        for (uint256 i; i < handler.actorCount(); ++i) {
            sum += pool.balanceOf(handler.actorAt(i));
        }
        assertEq(sum, pool.totalSupply());
    }

    function afterInvariant() external view {
        console.log("swapAForB      ", handler.calls("swapAForB"));
        console.log("swapBForA      ", handler.calls("swapBForA"));
        console.log("addLiquidity   ", handler.calls("addLiquidity"));
        console.log("removeLiquidity", handler.calls("removeLiquidity"));
        console.log("donate         ", handler.calls("donate"));
        console.log("sync / skim    ", handler.calls("sync"), handler.calls("skim"));
    }
}
