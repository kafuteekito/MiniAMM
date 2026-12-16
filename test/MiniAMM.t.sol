// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "./mocks/MockERC20.sol";
import {CallbackToken} from "./mocks/CallbackToken.sol";
import {ReentrancyAttacker} from "./mocks/ReentrancyAttacker.sol";

/// @notice Unit + fuzz tests for MiniAMM.
/// The pool used in most tests is the one from the task: 1 000 000 A / 4 000 000 B (price: 1 A = 4 B).
contract MiniAMMTest is Test {
    MiniAMM internal pool;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;

    address internal alice = makeAddr("alice"); // first LP
    address internal bob = makeAddr("bob"); // second LP
    address internal trader = makeAddr("trader");
    address internal DEAD = address(0xdEaD);

    uint256 internal constant INIT_A = 1_000_000;
    uint256 internal constant INIT_B = 4_000_000;

    function setUp() public {
        tokenA = new MockERC20("Token A", "TKA");
        tokenB = new MockERC20("Token B", "TKB");
        pool = new MiniAMM(tokenA, tokenB);

        address[3] memory users = [alice, bob, trader];
        for (uint256 i; i < users.length; ++i) {
            tokenA.mint(users[i], 1e30);
            tokenB.mint(users[i], 1e30);
            vm.startPrank(users[i]);
            tokenA.approve(address(pool), type(uint256).max);
            tokenB.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
    }

    // ---------------------------------------------------------------- helpers

    function _seed() internal returns (uint256 shares) {
        vm.prank(alice);
        (,, shares) = pool.addLiquidity(INIT_A, INIT_B, 0);
    }

    function _k() internal view returns (uint256) {
        return pool.reserveA() * pool.reserveB();
    }

    // =====================================================================
    //  STEP 1 — pure math
    // =====================================================================

    /// Values computed by hand:  out = in*997*rOut / (rIn*1000 + in*997)   (floor)
    function test_getAmountOut_handComputedValues() public view {
        // 100*997 = 99 700;   99 700*1000 / (1 000 000 + 99 700) = 99 700 000 / 1 099 700 = 90.66 -> 90
        assertEq(pool.getAmountOut(100, 1000, 1000), 90);
        // 997 000 000 / 1 997 000 = 499.25 -> 499   (paying 1000 into a 1000/1000 pool gets less than half)
        assertEq(pool.getAmountOut(1000, 1000, 1000), 499);
        // 498 500*3000 / (2 000 000 + 498 500) = 1 495 500 000 / 2 498 500 = 598.56 -> 598
        assertEq(pool.getAmountOut(500, 2000, 3000), 598);
        // the task example: 99 700 000*4 000 000 / 1 099 700 000 = 362 644.36 -> 362 644
        assertEq(pool.getAmountOut(100_000, 1_000_000, 4_000_000), 362_644);
        // 18-decimals: 997e18*200e18 / (100e18*1000 + 997e18) = 199 400e36 / 100 997e18
        assertEq(pool.getAmountOut(1e18, 100e18, 200e18), 1_974_316_068_794_122_597);
    }

    function test_getAmountOut_dustReturnsZeroWithoutRevert() public view {
        // 997*1000 / 1 000 997 = 0.996 -> 0
        assertEq(pool.getAmountOut(1, 1000, 1000), 0);
    }

    function test_quote() public view {
        assertEq(pool.quote(500_000, 1_000_000, 4_000_000), 2_000_000);
        assertEq(pool.quote(3, 2, 3), 4); // 9/2 = 4.5 -> 4 (rounds down)
    }

    function test_math_revertsOnZeroInputs() public {
        vm.expectRevert(MiniAMM.ZeroAmount.selector);
        pool.getAmountOut(0, 1000, 1000);
        vm.expectRevert(MiniAMM.InsufficientLiquidity.selector);
        pool.getAmountOut(100, 0, 1000);
        vm.expectRevert(MiniAMM.InsufficientLiquidity.selector);
        pool.getAmountOut(100, 1000, 0);

        vm.expectRevert(MiniAMM.ZeroAmount.selector);
        pool.quote(0, 1000, 1000);
        vm.expectRevert(MiniAMM.InsufficientLiquidity.selector);
        pool.quote(100, 0, 1000);
        vm.expectRevert(MiniAMM.InsufficientLiquidity.selector);
        pool.quote(100, 1000, 0);
    }

    /// Fuzz (required): the pool can never be drained by a single swap.
    function testFuzz_getAmountOut_alwaysBelowReserveOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public
        view
    {
        amountIn = bound(amountIn, 1, 1e30);
        reserveIn = bound(reserveIn, 1, 1e30);
        reserveOut = bound(reserveOut, 1, 1e30);
        assertLt(pool.getAmountOut(amountIn, reserveIn, reserveOut), reserveOut);
    }

    // =====================================================================
    //  STEP 2 — add liquidity
    // =====================================================================

    function test_addLiquidity_firstDeposit() public {
        vm.prank(alice);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(INIT_A, INIT_B, 0);

        assertEq(usedA, INIT_A);
        assertEq(usedB, INIT_B);
        // sqrt(1e6 * 4e6) = 2 000 000;  1000 locked, 1 999 000 to the provider
        assertEq(shares, 1_999_000);
        assertEq(pool.balanceOf(alice), 1_999_000);
        assertEq(pool.balanceOf(DEAD), 1000);
        assertEq(pool.totalSupply(), 2_000_000);
        assertEq(pool.reserveA(), INIT_A);
        assertEq(pool.reserveB(), INIT_B);
        assertEq(tokenA.balanceOf(address(pool)), INIT_A);
        assertEq(tokenB.balanceOf(address(pool)), INIT_B);
    }

    function test_addLiquidity_firstDepositMustExceedMinimumLiquidity() public {
        vm.prank(alice);
        vm.expectRevert(MiniAMM.InsufficientInitialLiquidity.selector);
        pool.addLiquidity(1000, 1000, 0); // sqrt = 1000, not > 1000

        vm.prank(alice);
        (,, uint256 shares) = pool.addLiquidity(1001, 1001, 0); // sqrt = 1001 -> 1 share
        assertEq(shares, 1);
    }

    function test_addLiquidity_secondProportionalDeposit() public {
        _seed();
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(500_000, 2_000_000, 0);

        assertEq(usedA, 500_000);
        assertEq(usedB, 2_000_000);
        // min(500 000*2e6/1e6, 2e6*2e6/4e6) = 1 000 000
        assertEq(shares, 1_000_000);
        assertEq(pool.reserveA(), 1_500_000);
        assertEq(pool.reserveB(), 6_000_000);
        assertEq(pool.totalSupply(), 3_000_000);
    }

    /// Too much B offered: only the B that matches the ratio is pulled, the rest stays with bob.
    function test_addLiquidity_unbalanced_excessBIsNotPulled() public {
        _seed();
        uint256 bBefore = tokenB.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = pool.addLiquidity(500_000, 3_000_000, 0);

        assertEq(usedA, 500_000);
        assertEq(usedB, 2_000_000); // optimalB = 500 000 * 4e6 / 1e6
        assertEq(shares, 1_000_000);
        assertEq(bBefore - tokenB.balanceOf(bob), 2_000_000); // the extra 1 000 000 B was NOT taken
        assertEq(tokenB.balanceOf(address(pool)), pool.reserveB());
    }

    /// Too much A offered: the second branch (optimalA) is used.
    function test_addLiquidity_unbalanced_excessAIsNotPulled() public {
        _seed();
        uint256 aBefore = tokenA.balanceOf(bob);
        vm.prank(bob);
        (uint256 usedA, uint256 usedB,) = pool.addLiquidity(800_000, 2_000_000, 0);

        // optimalB = 3 200 000 > 2 000 000  ->  optimalA = 2 000 000 * 1e6 / 4e6 = 500 000
        assertEq(usedA, 500_000);
        assertEq(usedB, 2_000_000);
        assertEq(aBefore - tokenA.balanceOf(bob), 500_000);
        assertEq(tokenA.balanceOf(address(pool)), pool.reserveA());
    }

    function test_addLiquidity_revertsOnSlippage() public {
        _seed();
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(MiniAMM.SlippageExceeded.selector, 1_000_000, 1_000_001));
        pool.addLiquidity(500_000, 2_000_000, 1_000_001);
    }

    function test_addLiquidity_revertsOnZeroAmountsOrZeroShares() public {
        vm.startPrank(alice);
        vm.expectRevert(MiniAMM.ZeroAmount.selector);
        pool.addLiquidity(0, 1000, 0);
        vm.expectRevert(MiniAMM.ZeroAmount.selector);
        pool.addLiquidity(1000, 0, 0);
        vm.stopPrank();

        _seed();
        // 1 wei of B is worth 0.25 A -> optimalA = 1 * 1e6 / 4e6 = 0 -> 0 shares
        vm.prank(bob);
        vm.expectRevert(MiniAMM.InsufficientSharesMinted.selector);
        pool.addLiquidity(1_000_000, 1, 0);
    }

    function test_addLiquidity_emitsEvent() public {
        vm.expectEmit(true, false, false, true, address(pool));
        emit MiniAMM.LiquidityAdded(alice, INIT_A, INIT_B, 1_999_000);
        _seed();
    }

    // =====================================================================
    //  STEP 3 — remove liquidity
    // =====================================================================

    function test_removeLiquidity_partial() public {
        _seed();
        uint256 aBefore = tokenA.balanceOf(alice);
        uint256 bBefore = tokenB.balanceOf(alice);

        vm.prank(alice);
        (uint256 amountA, uint256 amountB) = pool.removeLiquidity(999_500, 0, 0);

        // 999 500 * 1e6 / 2e6 = 499 750;   999 500 * 4e6 / 2e6 = 1 999 000
        assertEq(amountA, 499_750);
        assertEq(amountB, 1_999_000);
        assertEq(tokenA.balanceOf(alice) - aBefore, 499_750);
        assertEq(tokenB.balanceOf(alice) - bBefore, 1_999_000);
        assertEq(pool.balanceOf(alice), 999_500);
        assertEq(pool.reserveA(), 500_250);
        assertEq(pool.reserveB(), 2_001_000);
    }

    /// The last LP gets everything except the value of the 1000 locked shares, and the pool keeps working.
    function test_removeLiquidity_lastProvider() public {
        uint256 shares = _seed();
        vm.prank(alice);
        (uint256 amountA, uint256 amountB) = pool.removeLiquidity(shares, 0, 0);

        assertEq(amountA, 999_500); // 1 999 000 * 1e6 / 2e6
        assertEq(amountB, 3_998_000);
        assertEq(pool.totalSupply(), 1000); // only DEAD's shares remain
        assertEq(pool.balanceOf(DEAD), 1000);
        assertEq(pool.reserveA(), 500);
        assertEq(pool.reserveB(), 2000);

        // the pool is still usable: same price (1 A = 4 B), swaps and deposits work
        vm.prank(trader);
        assertEq(pool.swap(tokenA, 100, 0, trader), 332); // 99 700*2000 / (500 000 + 99 700)
        vm.prank(bob);
        (,, uint256 newShares) = pool.addLiquidity(600, 1_000_000, 0);
        assertGt(newShares, 0);
    }

    function test_removeLiquidity_revertsOnSlippage() public {
        _seed();
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(MiniAMM.SlippageExceeded.selector, 499_750, 499_751));
        pool.removeLiquidity(999_500, 499_751, 0);
        vm.expectRevert(abi.encodeWithSelector(MiniAMM.SlippageExceeded.selector, 1_999_000, 1_999_001));
        pool.removeLiquidity(999_500, 0, 1_999_001);
        vm.stopPrank();
    }

    function test_removeLiquidity_revertsOnZeroOrTooManyShares() public {
        _seed();
        vm.prank(alice);
        vm.expectRevert(MiniAMM.ZeroAmount.selector);
        pool.removeLiquidity(0, 0, 0);

        // bob has no shares -> _burn reverts
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, bob, 0, 1));
        pool.removeLiquidity(1, 0, 0);
    }

    function test_removeLiquidity_revertsWhenAnAmountRoundsToZero() public {
        // sqrt(1001 * 1 001 000 000) = 1 001 000 shares in total, alice gets 1 000 000 of them
        vm.prank(alice);
        pool.addLiquidity(1001, 1_001_000_000, 0);
        vm.prank(alice);
        vm.expectRevert(MiniAMM.InsufficientLiquidityBurned.selector);
        pool.removeLiquidity(1, 0, 0); // amountA = 1*1001/1 001 000 = 0
    }

    function test_removeLiquidity_emitsEvent() public {
        _seed();
        vm.expectEmit(true, false, false, true, address(pool));
        emit MiniAMM.LiquidityRemoved(alice, 499_750, 1_999_000, 999_500);
        vm.prank(alice);
        pool.removeLiquidity(999_500, 0, 0);
    }

    // =====================================================================
    //  STEP 4 — swap
    // =====================================================================

    /// The exact example from the task.
    function test_swap_AtoB_taskExample() public {
        _seed();
        uint256 kBefore = _k();
        uint256 bBefore = tokenB.balanceOf(trader);

        vm.prank(trader);
        uint256 out = pool.swap(tokenA, 100_000, 0, trader);

        assertEq(out, 362_644); // 363 636 without the fee
        assertEq(tokenB.balanceOf(trader) - bBefore, 362_644);
        assertEq(pool.reserveA(), 1_100_000);
        assertEq(pool.reserveB(), 3_637_356);
        assertEq(kBefore, 4_000_000_000_000);
        assertEq(_k(), 4_001_091_600_000); // k grew: the fee stays in the pool
    }

    function test_swap_BtoA() public {
        _seed();
        vm.prank(trader);
        uint256 out = pool.swap(tokenB, 400_000, 0, trader);

        // 398 800 000 * 1e6 / (4e9 + 398 800 000) = 90 661.09 -> 90 661
        assertEq(out, 90_661);
        assertEq(pool.reserveA(), 1_000_000 - 90_661);
        assertEq(pool.reserveB(), 4_400_000);
        assertGe(_k(), 4_000_000_000_000);
    }

    function test_swap_toAnotherRecipient() public {
        _seed();
        vm.prank(trader);
        pool.swap(tokenA, 100_000, 0, bob);
        assertEq(tokenB.balanceOf(bob), 1e30 + 362_644);
    }

    function test_swap_revertsBelowMinAmountOut() public {
        _seed();
        vm.prank(trader);
        vm.expectRevert(abi.encodeWithSelector(MiniAMM.SlippageExceeded.selector, 362_644, 362_645));
        pool.swap(tokenA, 100_000, 362_645, trader);

        vm.prank(trader); // exactly the minimum is fine
        assertEq(pool.swap(tokenA, 100_000, 362_644, trader), 362_644);
    }

    function test_swap_revertsOnBadInput() public {
        MockERC20 other = new MockERC20("Other", "OTH");
        vm.startPrank(trader);

        vm.expectRevert(MiniAMM.InsufficientLiquidity.selector); // empty pool
        pool.swap(tokenA, 100, 0, trader);
        vm.stopPrank();

        _seed();
        vm.startPrank(trader);
        vm.expectRevert(MiniAMM.InvalidToken.selector);
        pool.swap(other, 100, 0, trader);
        vm.expectRevert(MiniAMM.ZeroAddress.selector);
        pool.swap(tokenA, 100, 0, address(0));
        vm.expectRevert(MiniAMM.ZeroAmount.selector);
        pool.swap(tokenA, 0, 0, trader);
        vm.expectRevert(MiniAMM.InsufficientOutputAmount.selector); // 1 wei of B -> 0 A
        pool.swap(tokenB, 1, 0, trader);
        vm.stopPrank();
    }

    function test_swap_emitsEvent() public {
        _seed();
        vm.expectEmit(true, true, true, true, address(pool));
        emit MiniAMM.Swap(trader, address(tokenA), 100_000, 362_644, bob);
        vm.prank(trader);
        pool.swap(tokenA, 100_000, 0, bob);
    }

    /// A big trade moves the price much more than a small one (price impact).
    function test_swap_largeTradeHasLargerPriceImpact() public {
        _seed();
        uint256 smallOut = pool.getAmountOut(1_000, INIT_A, INIT_B); // 0.1 % of the reserve
        uint256 bigOut = pool.getAmountOut(500_000, INIT_A, INIT_B); // 50 % of the reserve
        // average price paid, in B per A, scaled by 1e6
        uint256 smallPrice = smallOut * 1e6 / 1_000;
        uint256 bigPrice = bigOut * 1e6 / 500_000;
        assertGt(smallPrice, 3_980_000); // ~3.98 B per A (spot is 4.0)
        assertLt(bigPrice, 2_700_000); // ~2.66 B per A
    }

    function testFuzz_swap_roundTripIsNeverProfitable(uint256 amountIn) public {
        _seed();
        amountIn = bound(amountIn, 2, 10_000_000);
        uint256 aBefore = tokenA.balanceOf(trader);

        vm.startPrank(trader);
        uint256 outB = pool.getAmountOut(amountIn, pool.reserveA(), pool.reserveB());
        vm.assume(outB > 0);
        pool.swap(tokenA, amountIn, 0, trader);
        uint256 outA = pool.getAmountOut(outB, pool.reserveB(), pool.reserveA());
        vm.assume(outA > 0);
        pool.swap(tokenB, outB, 0, trader);
        vm.stopPrank();

        assertLt(tokenA.balanceOf(trader), aBefore);
    }

    // =====================================================================
    //  STEP 5 — security
    // =====================================================================

    /// Donations (plain transfers to the pool) do not change reserves or the price.
    function test_donation_doesNotMovePrice() public {
        _seed();
        uint256 expectedOut = pool.getAmountOut(100_000, INIT_A, INIT_B);

        vm.startPrank(bob);
        tokenA.transfer(address(pool), 5_000_000);
        tokenB.transfer(address(pool), 1);
        vm.stopPrank();

        assertEq(pool.reserveA(), INIT_A);
        assertEq(pool.reserveB(), INIT_B);
        vm.prank(trader);
        assertEq(pool.swap(tokenA, 100_000, 0, trader), expectedOut);
    }

    function test_noApprove_revertsWithoutSideEffects() public {
        _seed();
        address eve = makeAddr("eve");
        tokenA.mint(eve, 1e24);
        tokenB.mint(eve, 1e24);
        uint256 supplyBefore = pool.totalSupply();

        vm.startPrank(eve);
        vm.expectRevert(); // ERC20InsufficientAllowance
        pool.addLiquidity(1000, 4000, 0);
        vm.expectRevert();
        pool.swap(tokenA, 1000, 0, eve);
        vm.stopPrank();

        assertEq(pool.totalSupply(), supplyBefore);
        assertEq(pool.balanceOf(eve), 0);
        assertEq(pool.reserveA(), INIT_A);
        assertEq(pool.reserveB(), INIT_B);
        assertEq(tokenA.balanceOf(eve), 1e24);
    }

    function test_noBalance_revertsWithoutSideEffects() public {
        _seed();
        address eve = makeAddr("eve");
        vm.startPrank(eve);
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        vm.expectRevert(); // ERC20InsufficientBalance
        pool.swap(tokenA, 1000, 0, eve);
        vm.stopPrank();
        assertEq(pool.reserveA(), INIT_A);
        assertEq(pool.reserveB(), INIT_B);
    }

    /// Share-inflation attack: attacker makes the first tiny deposit, then donates a lot and calls sync()
    /// to make one share very expensive. Thanks to the 1000 locked shares this costs the attacker almost
    /// all of the donation, while the victim loses well under 1 %.
    function test_inflationAttack_isUnprofitable() public {
        address attacker = makeAddr("attacker");
        address victim = makeAddr("victim");
        tokenA.mint(attacker, 1e22);
        tokenB.mint(attacker, 1e22);
        tokenA.mint(victim, 1e20);
        tokenB.mint(victim, 1e20);

        vm.startPrank(attacker);
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        (,, uint256 attackerShares) = pool.addLiquidity(1001, 1001, 0); // 1 share for the attacker
        tokenA.transfer(address(pool), 1e21);
        tokenB.transfer(address(pool), 1e21);
        pool.sync();
        vm.stopPrank();

        vm.startPrank(victim);
        tokenA.approve(address(pool), type(uint256).max);
        tokenB.approve(address(pool), type(uint256).max);
        (uint256 usedA,, uint256 victimShares) = pool.addLiquidity(1e20, 1e20, 0);
        (uint256 backA,) = pool.removeLiquidity(victimShares, 0, 0);
        vm.stopPrank();

        assertEq(attackerShares, 1);
        assertGt(victimShares, 0);
        assertGt(backA * 100, usedA * 99); // victim keeps > 99 %

        vm.prank(attacker);
        (uint256 attackerBackA,) = pool.removeLiquidity(attackerShares, 0, 0);
        assertLt(attackerBackA, 1e21 / 100); // attacker recovers < 1 % of the donation
    }

    /// Re-entrancy: tokenB calls the receiver back (ERC-777 style). The attacker buys B and, from the callback,
    /// tries to buy again at the stale price. The guard blocks it and the whole transaction reverts.
    function test_reentrancy_swapCallbackIsBlocked() public {
        (MiniAMM evilPool, MockERC20 a, CallbackToken b, ReentrancyAttacker attacker) = _deployCallbackPool();

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        attacker.attackSwap(100_000);

        assertEq(evilPool.reserveA(), INIT_A);
        assertEq(evilPool.reserveB(), INIT_B);
        assertEq(a.balanceOf(address(evilPool)), INIT_A);
        assertEq(b.balanceOf(address(evilPool)), INIT_B);
    }

    /// Same attack, but the attacker swallows the failed re-entry. The outer swap completes normally,
    /// the second (stale-price) swap never happens and the accounting stays exact.
    function test_reentrancy_swallowedReentryGainsNothing() public {
        (MiniAMM evilPool, MockERC20 a, CallbackToken b, ReentrancyAttacker attacker) = _deployCallbackPool();
        attacker.setCatchReentry(true);
        uint256 bBefore = b.balanceOf(address(attacker));

        attacker.attackSwap(100_000);

        assertTrue(attacker.reentryAttempted());
        assertFalse(attacker.reentrySucceeded());
        assertEq(bytes4(attacker.reentryRevertData()), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(b.balanceOf(address(attacker)) - bBefore, 362_644); // exactly one swap was executed
        assertEq(evilPool.reserveA(), 1_100_000);
        assertEq(evilPool.reserveB(), 3_637_356);
        assertEq(a.balanceOf(address(evilPool)), evilPool.reserveA());
        assertEq(b.balanceOf(address(evilPool)), evilPool.reserveB());
    }

    /// Re-entry from removeLiquidity's payout is blocked too.
    function test_reentrancy_removeLiquidityCallbackIsBlocked() public {
        (MiniAMM evilPool,,, ReentrancyAttacker attacker) = _deployCallbackPool();
        attacker.addLiquidity(100_000, 400_000);
        uint256 shares = evilPool.balanceOf(address(attacker));

        vm.expectRevert(ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        attacker.attackRemove(shares, 50_000);
        assertEq(evilPool.balanceOf(address(attacker)), shares);
    }

    function _deployCallbackPool()
        internal
        returns (MiniAMM evilPool, MockERC20 a, CallbackToken b, ReentrancyAttacker attacker)
    {
        a = new MockERC20("Token A", "TKA");
        b = new CallbackToken();
        evilPool = new MiniAMM(a, IERC20(address(b)));

        a.mint(alice, INIT_A);
        b.mint(alice, INIT_B);
        vm.startPrank(alice);
        a.approve(address(evilPool), type(uint256).max);
        b.approve(address(evilPool), type(uint256).max);
        evilPool.addLiquidity(INIT_A, INIT_B, 0);
        vm.stopPrank();

        attacker = new ReentrancyAttacker(evilPool, a, b);
        a.mint(address(attacker), 1_000_000);
        b.mint(address(attacker), 400_000);
    }

    // =====================================================================
    //  BONUS 1 — getAmountIn
    // =====================================================================

    function test_getAmountIn_examples() public view {
        // 1000*90*1000 / (910*997) = 90 000 000 / 907 270 = 99.2 -> 99, +1 -> 100
        assertEq(pool.getAmountIn(90, 1000, 1000), 100);
        assertEq(pool.getAmountIn(362_644, 1_000_000, 4_000_000), 100_000);
    }

    function test_getAmountIn_reverts() public {
        vm.expectRevert(MiniAMM.ZeroAmount.selector);
        pool.getAmountIn(0, 1000, 1000);
        vm.expectRevert(MiniAMM.InsufficientLiquidity.selector);
        pool.getAmountIn(10, 0, 1000);
        vm.expectRevert(MiniAMM.InsufficientLiquidity.selector);
        pool.getAmountIn(1000, 1000, 1000); // cannot take the whole reserve
    }

    /// Paying getAmountIn(x) always buys at least x: rounding is in favour of the pool.
    function testFuzz_getAmountIn_coversAmountOut(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        public
        view
    {
        // up to 1e24 (1M tokens with 18 decimals) so that even draining the pool to 1 wei cannot overflow
        reserveIn = bound(reserveIn, 1, 1e24);
        reserveOut = bound(reserveOut, 2, 1e24);
        amountOut = bound(amountOut, 1, reserveOut - 1);
        uint256 amountIn = pool.getAmountIn(amountOut, reserveIn, reserveOut);
        assertGe(pool.getAmountOut(amountIn, reserveIn, reserveOut), amountOut);
    }

    // =====================================================================
    //  BONUS 2 — sync / skim
    // =====================================================================

    function test_sync_absorbsDonation() public {
        _seed();
        vm.prank(bob);
        tokenA.transfer(address(pool), 10_000);

        vm.expectEmit(false, false, false, true, address(pool));
        emit MiniAMM.Sync(INIT_A + 10_000, INIT_B);
        vm.prank(trader); // anyone can call it
        pool.sync();

        assertEq(pool.reserveA(), INIT_A + 10_000);
        assertEq(pool.reserveB(), INIT_B);
    }

    function test_skim_returnsExcessAndKeepsReserves() public {
        _seed();
        vm.startPrank(bob);
        tokenA.transfer(address(pool), 7_000);
        tokenB.transfer(address(pool), 3_000);
        vm.stopPrank();

        address collector = makeAddr("collector");
        vm.prank(trader);
        pool.skim(collector);

        assertEq(tokenA.balanceOf(collector), 7_000);
        assertEq(tokenB.balanceOf(collector), 3_000);
        assertEq(pool.reserveA(), INIT_A);
        assertEq(pool.reserveB(), INIT_B);
        assertEq(tokenA.balanceOf(address(pool)), INIT_A);

        pool.skim(collector); // nothing left: does not revert
        vm.expectRevert(MiniAMM.ZeroAddress.selector);
        pool.skim(address(0));
    }

    // =====================================================================
    //  Liquidity round trip
    // =====================================================================

    /// Depositing and withdrawing immediately never returns more than was put in.
    function testFuzz_addRemove_neverProfitable(uint256 amountA, uint256 amountB) public {
        _seed();
        amountA = bound(amountA, 1, 1e24);
        amountB = bound(amountB, 1, 1e24);
        vm.startPrank(bob);
        (uint256 usedA, uint256 usedB, uint256 shares) = _tryAdd(amountA, amountB);
        vm.assume(shares > 0);
        (uint256 backA, uint256 backB) = pool.removeLiquidity(shares, 0, 0);
        vm.stopPrank();
        assertLe(backA, usedA);
        assertLe(backB, usedB);
    }

    function _tryAdd(uint256 a, uint256 b) internal returns (uint256, uint256, uint256) {
        try pool.addLiquidity(a, b, 0) returns (uint256 x, uint256 y, uint256 s) {
            return (x, y, s);
        } catch {
            return (0, 0, 0);
        }
    }
}
