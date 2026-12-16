// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test} from "forge-std/Test.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MiniAMM} from "../../src/MiniAMM.sol";
import {MockERC20} from "../mocks/MockERC20.sol";

/// @notice Drives random sequences of deposits, withdrawals, swaps, donations, sync and skim against the pool,
///         and replays every operation on an independent reference model (plain formulas, no Solidity tricks).
///         Any difference between pool and model, down to 1 wei, is recorded in `mismatch`.
contract AMMHandler is Test {
    MiniAMM public immutable pool;
    MockERC20 public immutable tokenA;
    MockERC20 public immutable tokenB;
    address public constant DEAD = address(0xdEaD);

    address[] internal actors;

    // ---- reference model ----
    uint256 public modelReserveA;
    uint256 public modelReserveB;
    uint256 public modelSupply;
    uint256 public pendingDonationA; // sent to the pool directly, not yet in reserves
    uint256 public pendingDonationB;

    // ---- ghost flags ----
    bool public mismatch;
    bool public kDecreasedOnSwap;
    bool public shareValueDecreased;
    uint256 public lastShareValue; // k * 1e18 / supply^2  ==  (sqrt(k) / supply)^2 * 1e18

    // ---- call counters (for the summary) ----
    mapping(bytes32 => uint256) public calls;

    constructor(MiniAMM pool_, MockERC20 a, MockERC20 b) {
        pool = pool_;
        tokenA = a;
        tokenB = b;
        actors.push(makeAddr("lp1"));
        actors.push(makeAddr("lp2"));
        actors.push(makeAddr("trader"));
        for (uint256 i; i < actors.length; ++i) {
            a.mint(actors[i], 1e30);
            b.mint(actors[i], 1e30);
            vm.startPrank(actors[i]);
            a.approve(address(pool_), type(uint256).max);
            b.approve(address(pool_), type(uint256).max);
            vm.stopPrank();
        }
    }

    /// @dev Called once from setUp: the first deposit (1 A = 4 B).
    function seed(uint256 amountA, uint256 amountB) external {
        vm.prank(actors[0]);
        pool.addLiquidity(amountA, amountB, 0);
        modelReserveA = amountA;
        modelReserveB = amountB;
        modelSupply = Math.sqrt(amountA * amountB);
        lastShareValue = _shareValue();
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function actorAt(uint256 i) external view returns (address) {
        return actors[i];
    }

    // =================================================================== actions

    function swapAForB(uint256 actorSeed, uint256 amountIn) external {
        _swap(actorSeed, amountIn, true);
    }

    function swapBForA(uint256 actorSeed, uint256 amountIn) external {
        _swap(actorSeed, amountIn, false);
    }

    function addLiquidity(uint256 actorSeed, uint256 amountA, uint256 amountB) external {
        address actor = _actor(actorSeed);
        amountA = bound(amountA, 1, 1e22);
        amountB = bound(amountB, 1, 1e22);

        // model
        uint256 usedA;
        uint256 usedB;
        uint256 optimalB = amountA * modelReserveB / modelReserveA;
        if (optimalB <= amountB) {
            (usedA, usedB) = (amountA, optimalB);
        } else {
            (usedA, usedB) = (amountB * modelReserveA / modelReserveB, amountB);
        }
        uint256 s1 = usedA * modelSupply / modelReserveA;
        uint256 s2 = usedB * modelSupply / modelReserveB;
        uint256 shares = s1 < s2 ? s1 : s2;

        vm.prank(actor);
        if (shares == 0) {
            try pool.addLiquidity(amountA, amountB, 0) {
                mismatch = true; // the model says it must revert
            } catch {}
            return;
        }
        (uint256 gotA, uint256 gotB, uint256 gotShares) = pool.addLiquidity(amountA, amountB, shares);
        if (gotA != usedA || gotB != usedB || gotShares != shares) mismatch = true;

        modelReserveA += usedA;
        modelReserveB += usedB;
        modelSupply += shares;
        calls["addLiquidity"]++;
        _afterAction();
    }

    function removeLiquidity(uint256 actorSeed, uint256 shares) external {
        address actor = _actor(actorSeed);
        uint256 balance = pool.balanceOf(actor);
        if (balance == 0) return;
        shares = bound(shares, 1, balance);

        uint256 amountA = shares * modelReserveA / modelSupply;
        uint256 amountB = shares * modelReserveB / modelSupply;

        vm.prank(actor);
        if (amountA == 0 || amountB == 0) {
            try pool.removeLiquidity(shares, 0, 0) {
                mismatch = true;
            } catch {}
            return;
        }
        (uint256 gotA, uint256 gotB) = pool.removeLiquidity(shares, amountA, amountB);
        if (gotA != amountA || gotB != amountB) mismatch = true;

        modelReserveA -= amountA;
        modelReserveB -= amountB;
        modelSupply -= shares;
        calls["removeLiquidity"]++;
        _afterAction();
    }

    /// Plain transfer to the pool: must not change reserves or price.
    function donate(uint256 actorSeed, uint256 amountA, uint256 amountB) external {
        address actor = _actor(actorSeed);
        amountA = bound(amountA, 0, 1e21);
        amountB = bound(amountB, 0, 1e21);
        vm.startPrank(actor);
        tokenA.transfer(address(pool), amountA);
        tokenB.transfer(address(pool), amountB);
        vm.stopPrank();
        pendingDonationA += amountA;
        pendingDonationB += amountB;
        calls["donate"]++;
        _afterAction();
    }

    function sync() external {
        pool.sync();
        modelReserveA += pendingDonationA;
        modelReserveB += pendingDonationB;
        pendingDonationA = 0;
        pendingDonationB = 0;
        calls["sync"]++;
        _afterAction();
    }

    function skim(uint256 actorSeed) external {
        pool.skim(_actor(actorSeed));
        pendingDonationA = 0;
        pendingDonationB = 0;
        calls["skim"]++;
        _afterAction();
    }

    // =================================================================== internals

    function _swap(uint256 actorSeed, uint256 amountIn, bool aToB) internal {
        address actor = _actor(actorSeed);
        amountIn = bound(amountIn, 1, 1e22);

        (uint256 rIn, uint256 rOut) = aToB ? (modelReserveA, modelReserveB) : (modelReserveB, modelReserveA);
        uint256 expectedOut = (amountIn * 997 * rOut) / (rIn * 1000 + amountIn * 997);

        if (expectedOut == 0) {
            vm.prank(actor);
            try pool.swap(aToB ? tokenA : tokenB, amountIn, 0, actor) {
                mismatch = true; // the model says the output rounds to 0, so the pool must revert
            } catch {}
            return;
        }

        uint256 kBefore = pool.reserveA() * pool.reserveB(); // read BEFORE vm.prank (a prank applies to the next call)
        vm.prank(actor);
        uint256 out = pool.swap(aToB ? tokenA : tokenB, amountIn, expectedOut, actor);
        if (out != expectedOut) mismatch = true;
        if (pool.reserveA() * pool.reserveB() < kBefore) kDecreasedOnSwap = true;

        if (aToB) {
            modelReserveA += amountIn;
            modelReserveB -= expectedOut;
        } else {
            modelReserveB += amountIn;
            modelReserveA -= expectedOut;
        }
        calls[aToB ? bytes32("swapAForB") : bytes32("swapBForA")]++;
        _afterAction();
    }

    function _afterAction() internal {
        uint256 value = _shareValue();
        if (value < lastShareValue) shareValueDecreased = true;
        lastShareValue = value;
    }

    function _shareValue() internal view returns (uint256) {
        uint256 supply = pool.totalSupply();
        return Math.mulDiv(pool.reserveA() * pool.reserveB(), 1e18, supply * supply);
    }

    function _actor(uint256 seed_) internal view returns (address) {
        return actors[seed_ % actors.length];
    }
}
