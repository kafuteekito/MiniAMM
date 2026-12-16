// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title MiniAMM — a constant-product market maker (Uniswap V2 idea) for ONE pair of tokens
/// @notice x * y = k. Liquidity providers deposit both tokens and receive LP shares (this contract IS the LP token).
///         Traders swap one token for the other and pay a 0.3% fee that stays in the pool.
/// @dev Reserves are tracked internally (`reserveA` / `reserveB`) and are never read from `balanceOf`,
///      so tokens sent to the pool directly cannot move the price. Every state-changing function is
///      `nonReentrant` and follows Checks -> Effects -> Interactions for outgoing transfers.
///      All integer rounding is in favour of the pool (i.e. of the existing LPs).
contract MiniAMM is ERC20, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // ============================================================
    //  PROVIDED PART (identical to the student starter file)
    // ============================================================
    uint256 public constant MINIMUM_LIQUIDITY = 1000;   // shares locked forever at the first deposit
    address public constant DEAD = address(0xdEaD);     // where the locked shares live
    uint256 public constant FEE_NUMERATOR = 997;        // 0.3% fee  ->  trader keeps 997/1000 of the input
    uint256 public constant FEE_DENOMINATOR = 1000;

    IERC20 public immutable tokenA;
    IERC20 public immutable tokenB;
    uint256 public reserveA;    // the pool's INTERNAL accounting of tokenA (not balanceOf!)
    uint256 public reserveB;

    event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event Swap(address indexed sender, address indexed tokenIn, uint256 amountIn, uint256 amountOut, address indexed to);

    constructor(IERC20 a, IERC20 b) ERC20("MiniAMM LP", "MLP") {
        require(address(a) != address(0) && address(b) != address(0), "zero token");
        require(address(a) != address(b), "identical tokens");
        tokenA = a;
        tokenB = b;
    }

    // ============================================================
    //  YOUR CODE STARTS HERE
    // ============================================================

    /// @notice Emitted when `sync()` overwrites the reserves with the real token balances.
    event Sync(uint256 reserveA, uint256 reserveB);

    /// @notice An input amount (deposit, swap input or quote input) is zero.
    error ZeroAmount();
    /// @notice A recipient address is the zero address.
    error ZeroAddress();
    /// @notice `tokenIn` is neither `tokenA` nor `tokenB`.
    error InvalidToken();
    /// @notice A reserve is zero: the pool is empty, so there is no price.
    error InsufficientLiquidity();
    /// @notice The first deposit must produce more than `MINIMUM_LIQUIDITY` shares.
    error InsufficientInitialLiquidity();
    /// @notice The deposit is too small to mint even one share.
    error InsufficientSharesMinted();
    /// @notice Burning these shares would pay out zero of at least one token.
    error InsufficientLiquidityBurned();
    /// @notice The swap output rounds down to zero.
    error InsufficientOutputAmount();
    /// @notice The pool returns less than the caller's minimum (`actual < minimum`).
    error SlippageExceeded(uint256 actual, uint256 minimum);

    // ------------------------------------------------------------
    // STEP 1 — pure math (no state)
    // ------------------------------------------------------------

    /// @notice Amount of the other token that keeps the current pool ratio (no fee): `amountIn * reserveOut / reserveIn`.
    /// @dev Used to size proportional deposits. Rounds down.
    /// @param amountIn Amount of the first token.
    /// @param reserveIn Pool reserve of the first token.
    /// @param reserveOut Pool reserve of the other token.
    /// @return The equivalent amount of the other token at the current ratio.
    function quote(uint256 amountIn, uint256 reserveIn, uint256 reserveOut) public pure returns (uint256) {
        if (amountIn == 0) revert ZeroAmount();
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();
        return amountIn * reserveOut / reserveIn;
    }

    /// @notice Output of an exact-input swap after the 0.3% fee (Uniswap V2 formula).
    /// @dev `out = amountIn*997*reserveOut / (reserveIn*1000 + amountIn*997)`, rounded down (in favour of the pool).
    ///      The result is always strictly less than `reserveOut`. It may be 0 for dust inputs; that does not revert here.
    /// @param amountIn Exact amount of the input token the trader pays.
    /// @param reserveIn Pool reserve of the input token.
    /// @param reserveOut Pool reserve of the output token.
    /// @return amountOut Amount of the output token the trader receives.
    function getAmountOut(uint256 amountIn, uint256 reserveIn, uint256 reserveOut)
        public
        pure
        returns (uint256 amountOut)
    {
        if (amountIn == 0) revert ZeroAmount();
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();
        uint256 inWithFee = amountIn * FEE_NUMERATOR;
        amountOut = inWithFee * reserveOut / (reserveIn * FEE_DENOMINATOR + inWithFee);
    }

    // ------------------------------------------------------------
    // STEP 2 — add liquidity
    // ------------------------------------------------------------

    /// @notice Deposits both tokens and mints LP shares to the caller.
    /// @dev The caller must `approve` both tokens to this contract first.
    ///      First deposit: takes both amounts as given (this sets the price), mints `sqrt(a*b)` shares,
    ///      of which `MINIMUM_LIQUIDITY` go to `DEAD` forever and the rest to the caller.
    ///      Later deposits: takes only the amounts that keep the pool ratio; the excess stays with the caller.
    ///      Shares are `min(usedA*supply/reserveA, usedB*supply/reserveB)`, rounded down.
    /// @param amountADesired Maximum amount of tokenA the caller is willing to deposit.
    /// @param amountBDesired Maximum amount of tokenB the caller is willing to deposit.
    /// @param minShares Slippage guard: reverts if fewer shares would be minted to the caller.
    /// @return usedA Amount of tokenA actually pulled from the caller.
    /// @return usedB Amount of tokenB actually pulled from the caller.
    /// @return shares LP shares minted to the caller (excluding the locked `MINIMUM_LIQUIDITY`).
    function addLiquidity(uint256 amountADesired, uint256 amountBDesired, uint256 minShares)
        external
        nonReentrant
        returns (uint256 usedA, uint256 usedB, uint256 shares)
    {
        // ---- checks + calculation ----
        if (amountADesired == 0 || amountBDesired == 0) revert ZeroAmount();

        uint256 supply = totalSupply();
        if (supply == 0) {
            (usedA, usedB) = (amountADesired, amountBDesired);
            uint256 root = Math.sqrt(usedA * usedB);
            if (root <= MINIMUM_LIQUIDITY) revert InsufficientInitialLiquidity();
            shares = root - MINIMUM_LIQUIDITY;
        } else {
            uint256 _reserveA = reserveA;
            uint256 _reserveB = reserveB;
            uint256 optimalB = quote(amountADesired, _reserveA, _reserveB);
            if (optimalB <= amountBDesired) {
                (usedA, usedB) = (amountADesired, optimalB);
            } else {
                // optimalA <= amountADesired is guaranteed by the branch condition
                uint256 optimalA = quote(amountBDesired, _reserveB, _reserveA);
                (usedA, usedB) = (optimalA, amountBDesired);
            }
            shares = Math.min(usedA * supply / _reserveA, usedB * supply / _reserveB);
        }
        if (shares == 0) revert InsufficientSharesMinted();
        if (shares < minShares) revert SlippageExceeded(shares, minShares);

        // ---- pull ONLY the used amounts ----
        tokenA.safeTransferFrom(msg.sender, address(this), usedA);
        tokenB.safeTransferFrom(msg.sender, address(this), usedB);

        // ---- mint + accounting ----
        if (supply == 0) _mint(DEAD, MINIMUM_LIQUIDITY);
        _mint(msg.sender, shares);
        reserveA += usedA;
        reserveB += usedB;

        emit LiquidityAdded(msg.sender, usedA, usedB, shares);
    }

    // ------------------------------------------------------------
    // STEP 3 — remove liquidity
    // ------------------------------------------------------------

    /// @notice Burns LP shares and returns the caller's pro-rata part of both reserves.
    /// @dev `amountX = shares * reserveX / totalSupply`, rounded down (the pool never pays out extra).
    ///      Reserves are reduced BEFORE the tokens are sent (Checks -> Effects -> Interactions).
    ///      The `MINIMUM_LIQUIDITY` shares held by `DEAD` can never be burned, so the pool never becomes empty.
    /// @param shares Number of LP shares to burn.
    /// @param minAmountA Slippage guard: minimum tokenA to receive.
    /// @param minAmountB Slippage guard: minimum tokenB to receive.
    /// @return amountA Amount of tokenA sent to the caller.
    /// @return amountB Amount of tokenB sent to the caller.
    function removeLiquidity(uint256 shares, uint256 minAmountA, uint256 minAmountB)
        external
        nonReentrant
        returns (uint256 amountA, uint256 amountB)
    {
        // ---- checks ----
        if (shares == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        // Reverts with ERC20InsufficientBalance if the caller holds fewer shares (this also covers supply == 0,
        // and guarantees shares <= supply, so the divisions below are safe).
        _burn(msg.sender, shares);

        amountA = shares * reserveA / supply;
        amountB = shares * reserveB / supply;
        if (amountA == 0 || amountB == 0) revert InsufficientLiquidityBurned();
        if (amountA < minAmountA) revert SlippageExceeded(amountA, minAmountA);
        if (amountB < minAmountB) revert SlippageExceeded(amountB, minAmountB);

        // ---- effects ----
        reserveA -= amountA;
        reserveB -= amountB;

        // ---- interactions ----
        tokenA.safeTransfer(msg.sender, amountA);
        tokenB.safeTransfer(msg.sender, amountB);

        emit LiquidityRemoved(msg.sender, amountA, amountB, shares);
    }

    // ------------------------------------------------------------
    // STEP 4 — swap an exact input amount
    // ------------------------------------------------------------

    /// @notice Swaps an exact `amountIn` of `tokenIn` for the other token, paying a 0.3% fee to the LPs.
    /// @dev The caller must `approve` `tokenIn` first. Order: checks -> pull input -> update reserves -> send output.
    ///      `reserveIn * reserveOut` never decreases (the fee makes it grow).
    /// @param tokenIn Token the caller pays with; must be `tokenA` or `tokenB`.
    /// @param amountIn Exact amount of `tokenIn` to pay.
    /// @param minAmountOut Slippage guard: reverts if the output is lower.
    /// @param to Recipient of the output token (cannot be the zero address).
    /// @return amountOut Amount of the other token sent to `to`.
    function swap(IERC20 tokenIn, uint256 amountIn, uint256 minAmountOut, address to)
        external
        nonReentrant
        returns (uint256 amountOut)
    {
        // ---- checks ----
        bool aToB = address(tokenIn) == address(tokenA);
        if (!aToB && address(tokenIn) != address(tokenB)) revert InvalidToken();
        if (to == address(0)) revert ZeroAddress();

        (uint256 reserveIn, uint256 reserveOut) = aToB ? (reserveA, reserveB) : (reserveB, reserveA);
        if (reserveIn == 0 || reserveOut == 0) revert InsufficientLiquidity();

        amountOut = getAmountOut(amountIn, reserveIn, reserveOut); // reverts on amountIn == 0
        if (amountOut == 0) revert InsufficientOutputAmount();
        if (amountOut < minAmountOut) revert SlippageExceeded(amountOut, minAmountOut);

        // ---- pull the input ----
        tokenIn.safeTransferFrom(msg.sender, address(this), amountIn);

        // ---- effects: reserves are final BEFORE anything leaves the pool ----
        if (aToB) {
            reserveA = reserveIn + amountIn;
            reserveB = reserveOut - amountOut;
        } else {
            reserveB = reserveIn + amountIn;
            reserveA = reserveOut - amountOut;
        }

        // ---- interactions ----
        (aToB ? tokenB : tokenA).safeTransfer(to, amountOut);

        emit Swap(msg.sender, address(tokenIn), amountIn, amountOut, to);
    }

    // ------------------------------------------------------------
    // STEP 5 — security
    // `nonReentrant` is on every state-changing function (addLiquidity, removeLiquidity, swap, sync, skim),
    // and reserves are always updated before tokens are sent out (Checks -> Effects -> Interactions).
    // ------------------------------------------------------------

    // ------------------------------------------------------------
    // BONUS 1 — getAmountIn
    // ------------------------------------------------------------

    /// @notice Input needed to receive exactly `amountOut` (inverse of `getAmountOut`, fee included).
    /// @dev `in = reserveIn*amountOut*1000 / ((reserveOut-amountOut)*997) + 1`. The `+1` rounds up, in favour of the pool,
    ///      so `getAmountOut(getAmountIn(x)) >= x` always holds.
    /// @param amountOut Exact amount of the output token wanted.
    /// @param reserveIn Pool reserve of the input token.
    /// @param reserveOut Pool reserve of the output token; must be greater than `amountOut`.
    /// @return amountIn Amount of the input token to pay.
    function getAmountIn(uint256 amountOut, uint256 reserveIn, uint256 reserveOut)
        public
        pure
        returns (uint256 amountIn)
    {
        if (amountOut == 0) revert ZeroAmount();
        if (reserveIn == 0 || amountOut >= reserveOut) revert InsufficientLiquidity();
        uint256 numerator = reserveIn * amountOut * FEE_DENOMINATOR;
        uint256 denominator = (reserveOut - amountOut) * FEE_NUMERATOR;
        amountIn = numerator / denominator + 1;
    }

    // ------------------------------------------------------------
    // BONUS 2 — donations
    // ------------------------------------------------------------

    /// @notice Accepts tokens sent to the pool directly: sets the reserves to the real token balances.
    /// @dev Callable by anyone. With standard tokens the balance is never below the reserve, so this can only
    ///      increase the reserves, i.e. the donation becomes a gift to the current LPs.
    function sync() external nonReentrant {
        uint256 balanceA = tokenA.balanceOf(address(this));
        uint256 balanceB = tokenB.balanceOf(address(this));
        reserveA = balanceA;
        reserveB = balanceB;
        emit Sync(balanceA, balanceB);
    }

    /// @notice Sends tokens that were sent to the pool directly (`balance - reserve`) to `to`. Reserves do not change.
    /// @dev Callable by anyone. Zero excess is skipped (some tokens revert on zero-value transfers).
    /// @param to Recipient of the excess tokens.
    function skim(address to) external nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 excessA = tokenA.balanceOf(address(this)) - reserveA;
        uint256 excessB = tokenB.balanceOf(address(this)) - reserveB;
        if (excessA > 0) tokenA.safeTransfer(to, excessA);
        if (excessB > 0) tokenB.safeTransfer(to, excessB);
    }
}
