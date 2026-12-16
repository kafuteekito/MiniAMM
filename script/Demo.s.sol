// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Script, console} from "forge-std/Script.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {MockERC20} from "../test/mocks/MockERC20.sol";

/// @title Guided tour of MiniAMM
/// @notice Runs a full story (create pool, add liquidity, swap, price impact, slippage guard, donation,
///         withdraw) on Foundry's in-memory EVM and prints every number. No node, no keys, nothing is sent anywhere:
///
///             forge script script/Demo.s.sol
contract Demo is Script {
    MiniAMM internal pool;
    MockERC20 internal tokenA;
    MockERC20 internal tokenB;

    address internal alice = makeAddr("alice"); // first liquidity provider
    address internal bob = makeAddr("bob"); // second liquidity provider
    address internal trader = makeAddr("trader");
    address internal donor = makeAddr("donor");

    uint256 internal aliceShares;
    uint256 internal bobShares;

    function run() external {
        _setUp();
        _step1CreatePool();
        _step2SecondProvider();
        _step3Swap();
        _step4PriceImpact();
        _step5Slippage();
        _step6Donation();
        _step7Withdraw();
        _step8LockedLiquidity();
        console.log("");
    }

    function _step1CreatePool() internal {
        _title("1. Alice creates the pool: 1,000,000 A + 4,000,000 B  (so 1 A = 4 B)");
        vm.prank(alice);
        (,, aliceShares) = pool.addLiquidity(1_000_000, 4_000_000, 0);
        console.log("   shares = sqrt(1,000,000 * 4,000,000) =", _n(pool.totalSupply()));
        console.log("   Alice gets                            ", _n(aliceShares));
        console.log("   locked forever at 0x...dEaD           ", _n(pool.balanceOf(pool.DEAD())));
        _state();
    }

    function _step2SecondProvider() internal {
        _title("2. Bob adds liquidity but offers too much B: 500,000 A + 3,000,000 B");
        uint256 bobB = tokenB.balanceOf(bob);
        vm.prank(bob);
        uint256 usedA;
        uint256 usedB;
        (usedA, usedB, bobShares) = pool.addLiquidity(500_000, 3_000_000, 0);
        console.log("   pool takes A:", _n(usedA));
        console.log("   pool takes B:", _n(usedB), "  (only what keeps 1 A = 4 B)");
        console.log("   B left in Bob's wallet:", _n(3_000_000 - (bobB - tokenB.balanceOf(bob))));
        console.log("   Bob gets shares:", _n(bobShares));
        _state();
    }

    function _step3Swap() internal {
        _title("3. Trader swaps 150,000 A -> B");
        uint256 kBefore = pool.reserveA() * pool.reserveB();
        uint256 noFee = 150_000 * pool.reserveB() / (pool.reserveA() + 150_000);
        vm.prank(trader);
        uint256 out = pool.swap(tokenA, 150_000, 0, trader);
        console.log("   without the 0.3% fee he would get:", _n(noFee));
        console.log("   with the fee he gets             :", _n(out));
        console.log("   k before:", _n(kBefore));
        console.log("   k after :", _n(pool.reserveA() * pool.reserveB()), " <- grew: the fee stays in the pool");
        _state();
    }

    function _step4PriceImpact() internal view {
        _title("4. Price impact: the bigger the trade, the worse the average price");
        uint256 spot = pool.reserveB() * 1e4 / pool.reserveA();
        console.log("   spot price now:", _dec(spot, 4), "B per A");
        uint256[4] memory sizes = [uint256(1_000), 50_000, 300_000, 1_500_000];
        for (uint256 i; i < sizes.length; ++i) {
            uint256 o = pool.getAmountOut(sizes[i], pool.reserveA(), pool.reserveB());
            uint256 avg = o * 1e4 / sizes[i];
            console.log(
                string.concat(
                    "   sell ",
                    _pad(_n(sizes[i]), 9),
                    " A -> get ",
                    _pad(_n(o), 9),
                    " B   avg price ",
                    _dec(avg, 4),
                    "   (",
                    _dec((spot - avg) * 1e4 / spot, 2),
                    "% below spot)"
                )
            );
        }
    }

    function _step5Slippage() internal {
        _title("5. Slippage protection: trader demands at least 1 B more than the pool can give");
        uint256 expected = pool.getAmountOut(10_000, pool.reserveA(), pool.reserveB());
        console.log("   pool would give:", _n(expected), " trader asks minAmountOut =", _n(expected + 1));
        vm.prank(trader);
        try pool.swap(tokenA, 10_000, expected + 1, trader) {
            console.log("   !!! swap went through (should not happen)");
        } catch (bytes memory reason) {
            // forge-lint: disable-next-line(unsafe-typecast)
            bool isSlippage = bytes4(reason) == MiniAMM.SlippageExceeded.selector;
            console.log("   swap REVERTED with SlippageExceeded:", isSlippage);
            console.log("   nothing changed, the trader keeps his tokens");
        }
    }

    function _step6Donation() internal {
        _title("6. Someone sends 1,000,000 A straight to the pool (no function call)");
        uint256 quoteBefore = pool.getAmountOut(10_000, pool.reserveA(), pool.reserveB());
        vm.prank(donor);
        require(tokenA.transfer(address(pool), 1_000_000), "transfer failed");
        console.log("   pool balance of A:", _n(tokenA.balanceOf(address(pool))));
        console.log("   reserveA         :", _n(pool.reserveA()), " <- internal books, unchanged");
        console.log(
            "   price for 10,000 A before / after:",
            _n(quoteBefore),
            "/",
            _n(pool.getAmountOut(10_000, pool.reserveA(), pool.reserveB()))
        );
        pool.skim(donor);
        console.log("   skim(donor) sends the extra back, donor has again:", _n(tokenA.balanceOf(donor)));
    }

    function _step7Withdraw() internal {
        _title("7. Alice and Bob withdraw everything: one share is now worth more (the fees)");
        uint256 supply = pool.totalSupply();
        console.log("   sqrt(k) / totalSupply at the start: 1.000000");
        console.log(
            "   sqrt(k) / totalSupply now         :", _dec(_sqrt(pool.reserveA() * pool.reserveB()) * 1e6 / supply, 6)
        );
        vm.prank(alice);
        (uint256 aOut, uint256 bOut) = pool.removeLiquidity(aliceShares, 0, 0);
        console.log("   Alice burns", _n(aliceShares), "shares ->");
        console.log("        A:", _n(aOut), "  B:", _n(bOut));
        vm.prank(bob);
        (aOut, bOut) = pool.removeLiquidity(bobShares, 0, 0);
        console.log("   Bob   burns", _n(bobShares), "shares ->");
        console.log("        A:", _n(aOut), "  B:", _n(bOut));
    }

    function _step8LockedLiquidity() internal {
        _title("8. Every LP is gone, but the 1000 locked shares keep the pool alive");
        _state();
        vm.prank(trader);
        uint256 out = pool.swap(tokenA, 100, 0, trader);
        console.log("   a 100 A swap still works and returns", _n(out), "B");
    }

    // ====================================================================== helpers

    function _setUp() internal {
        tokenA = new MockERC20("Token A", "TKA");
        tokenB = new MockERC20("Token B", "TKB");
        pool = new MiniAMM(tokenA, tokenB);
        address[4] memory users = [alice, bob, trader, donor];
        for (uint256 i; i < users.length; ++i) {
            tokenA.mint(users[i], 10_000_000);
            tokenB.mint(users[i], 10_000_000);
            vm.startPrank(users[i]);
            tokenA.approve(address(pool), type(uint256).max); // the approve step every user does once
            tokenB.approve(address(pool), type(uint256).max);
            vm.stopPrank();
        }
        console.log("");
        console.log("MiniAMM guided tour   (pool deployed at", address(pool), ")");
    }

    function _state() internal view {
        uint256 ra = pool.reserveA();
        uint256 rb = pool.reserveB();
        console.log(
            string.concat(
                "   >> reserves: ",
                _n(ra),
                " A / ",
                _n(rb),
                " B   price: 1 A = ",
                _dec(rb * 1e4 / ra, 4),
                " B   LP shares: ",
                _n(pool.totalSupply())
            )
        );
    }

    function _title(string memory t) internal pure {
        console.log("-------------------------------------------------------------------------------");
        console.log(t);
    }

    /// 1234567 -> "1,234,567"
    function _n(uint256 v) internal pure returns (string memory) {
        bytes memory s = bytes(vm.toString(v));
        uint256 commas = (s.length - 1) / 3;
        bytes memory r = new bytes(s.length + commas);
        uint256 j = r.length;
        for (uint256 i = s.length; i > 0; --i) {
            uint256 fromEnd = s.length - i;
            if (fromEnd > 0 && fromEnd % 3 == 0) r[--j] = ",";
            r[--j] = s[i - 1];
        }
        return string(r);
    }

    /// (36264, 4) -> "3.6264"
    function _dec(uint256 scaled, uint256 decimals) internal pure returns (string memory) {
        uint256 unit = 10 ** decimals;
        string memory frac = vm.toString(scaled % unit);
        while (bytes(frac).length < decimals) frac = string.concat("0", frac);
        return string.concat(vm.toString(scaled / unit), ".", frac);
    }

    function _pad(string memory s, uint256 width) internal pure returns (string memory) {
        while (bytes(s).length < width) s = string.concat(" ", s);
        return s;
    }

    function _sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x + 1) / 2;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}
