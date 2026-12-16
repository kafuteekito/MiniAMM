# MiniAMM — a constant-product AMM in the style of Uniswap V2

A single-pair decentralized exchange built on one formula, `x · y = k`.
Liquidity providers deposit two tokens and receive LP shares (the pool contract **is** the ERC-20 LP token);
traders swap one token for the other and pay a 0.3 % fee that stays in the pool and belongs to the LPs.

- **Contract:** [`src/MiniAMM.sol`](src/MiniAMM.sol) — OpenZeppelin v5 (`ERC20`, `SafeERC20`, `ReentrancyGuard`, `Math`)
- **Tests:** 48 Foundry tests — unit, fuzz, re-entrancy attacks, and stateful invariant tests checked against an independent reference model
- **Coverage:** 100 % lines, 91.9 % branches, 100 % functions of `MiniAMM.sol` (`forge coverage --ir-minimum`, Foundry 1.10.1)

---

## Contents

1. [How it differs from Uniswap V2](#1-how-it-differs-from-uniswap-v2)
2. [The math](#2-the-math)
3. [Price impact: why big trades move the price more](#3-price-impact-why-big-trades-move-the-price-more)
4. [Security model](#4-security-model)
5. [Known limitations](#5-known-limitations)
6. [Tests](#6-tests)
7. [Run it (and demo)](#7-run-it)

---

## 1. How it differs from Uniswap V2

Same formula, same 0.3 % fee, same `MINIMUM_LIQUIDITY` trick — so for the same reserves `getAmountOut`
returns exactly what a Uniswap V2 pair would. Everything around the formula is deliberately smaller:

| | Uniswap V2 | MiniAMM |
|---|---|---|
| Pools | Factory deploys one pair per token pair | One contract, one pair |
| Swap API | Low-level `swap(amount0Out, amount1Out, to, data)` on the pair; exact-in / exact-out via a Router | `swap(tokenIn, amountIn, minAmountOut, to)` — exact input only, slippage check built in |
| Reserve updates | Reads `balanceOf` after transfers and derives the amounts in | Updates reserves by the amounts it moved itself; `balanceOf` is only read in `sync` / `skim` |
| Flash swaps | Yes (`data` callback, pay at the end) | **No** |
| Price oracle | TWAP accumulators `price0CumulativeLast` / `price1CumulativeLast` | **No** |
| Protocol fee | Optional 1/6 of the fee to `feeTo` (`kLast`) | No |
| Multi-hop / deadline | Router: paths, `deadline` | No router, no deadline |
| LP token | ERC-20 + `permit` (EIP-2612) | Plain ERC-20 (`MiniAMM LP`, `MLP`) |
| Reserve type | `uint112` packed with a timestamp | `uint256` |
| `sync()` / `skim()` | Yes | Yes |

---

## 2. The math

### 2.1 Deriving `getAmountOut` from `x · y = k`

Let `x = reserveIn`, `y = reserveOut`, the trader pays `Δx` and receives `Δy`.
The fee is taken from the input: only `γ·Δx` counts toward the invariant, with `γ = 997/1000`.

```
(x + γ·Δx) · (y − Δy) = x · y                      the invariant must hold for the fee-adjusted input
            y − Δy    = x·y / (x + γ·Δx)
                Δy    = y − x·y / (x + γ·Δx)
                Δy    = y·(x + γ·Δx − x) / (x + γ·Δx)
                Δy    = γ·Δx·y / (x + γ·Δx)
                Δy    = 997·Δx·y / (1000·x + 997·Δx)  multiply top and bottom by 1000 → integers only
```

That last line is exactly the code:

```solidity
uint256 inWithFee = amountIn * 997;
amountOut = inWithFee * reserveOut / (reserveIn * 1000 + inWithFee); // rounds down
```

Two consequences:

- **The pool can't be drained by one swap:** `Δy / y = γΔx / (x + γΔx) < 1`, so `amountOut < reserveOut` for any input (fuzz-tested).
- **`k` grows on every swap:** the pool keeps the *full* `Δx`, so `(x + Δx)(y − Δy) > (x + γΔx)(y − Δy) = x·y`. Rounding `Δy` down only adds to that. The growth is the fee, and it belongs to the LPs.

Worked example from the spec — pool `1 000 000 A / 4 000 000 B`, trader sells `100 000 A`:

| | |
|---|---|
| without fee | `100 000 · 4 000 000 / 1 100 000 = 363 636` |
| with fee | `99 700 000 · 4 000 000 / 1 099 700 000 = 362 644` |
| reserves after | `1 100 000 A` / `3 637 356 B` |
| `k` before → after | `4 000 000 000 000` → `4 001 091 600 000` |

### 2.2 `getAmountIn` (inverse)

Solve the same equation for `Δx`:

```
Δx = x·Δy / (γ·(y − Δy)) = 1000·x·Δy / (997·(y − Δy))        (+1 → round UP, in favour of the pool)
```

Because of the `+1`, `getAmountOut(getAmountIn(Δy)) ≥ Δy` always holds (fuzz-tested). Example: `getAmountIn(90, 1000, 1000) = 100`.

### 2.3 LP shares

- **First deposit** sets the price. Shares = `sqrt(amountA · amountB)` — the geometric mean, which doesn't depend on which token you
  count in. `MINIMUM_LIQUIDITY = 1000` of them are minted to `0x…dEaD` forever. Example: `(1 000 000, 4 000 000)` →
  `2 000 000` shares → provider gets `1 999 000`, `DEAD` holds `1 000`.
- **Later deposits** must keep the ratio. The caller passes *desired* amounts; the pool takes only what matches the ratio
  (`quote = amountIn · reserveOut / reserveIn`) and leaves the rest with the caller:

  ```
  optimalB = quote(amountADesired, reserveA, reserveB)
  if optimalB <= amountBDesired:  use (amountADesired, optimalB)
  else:                           use (quote(amountBDesired, reserveB, reserveA), amountBDesired)
  shares = min(usedA · supply / reserveA,  usedB · supply / reserveB)
  ```
- **Withdrawal:** `amountX = shares · reserveX / supply`, rounded down.

Value of one share is `sqrt(reserveA · reserveB) / totalSupply`. Every rounding above makes that number go **up** or stay
the same, never down — which is checked as an invariant (see [§6](#6-tests)).

---

## 3. Price impact: why big trades move the price more

![Average execution price and post-trade spot price vs trade size](docs/price-impact.svg)

The spot price is `y / x = 4 B per A`. A trader selling `Δx` gets an *average* price of
`Δy / Δx = γ·y / (x + γ·Δx)`, which falls as `Δx` grows: the trade walks along the curve `x·y = k`, and every next unit of A
buys less B than the one before. After the trade the spot price is `(y − Δy) / (x + Δx)`, lower still — that is the
"price moved" part the next trader sees.

| Trade size (A) | % of reserveA | amountOut (B) | Avg price (B per A) | Below spot 4.0 (fee + slippage) | Spot after |
|---:|---:|---:|---:|---:|---:|
| 1,000 | 0.1 % | 3,984 | 3.9840 | 0.40 % | 3.9920 |
| 10,000 | 1 % | 39,486 | 3.9486 | 1.29 % | 3.9213 |
| 50,000 | 5 % | 189,931 | 3.7986 | 5.03 % | 3.6286 |
| 100,000 | 10 % | 362,644 | 3.6264 | 9.34 % | 3.3067 |
| 250,000 | 25 % | 798,078 | 3.1923 | 20.19 % | 2.5615 |
| 500,000 | 50 % | 1,330,663 | 2.6613 | 33.47 % | 1.7796 |
| 1,000,000 | 100 % | 1,996,995 | 1.9970 | 50.08 % | 1.0015 |

Rule of thumb: for small trades the cost is roughly `fee + trade size / reserve` (0.3 % + 1 % for a 1 % trade).
Doubling the pool's reserves halves the slippage for the same trade — that's why deep liquidity matters.
The chart and table are generated from the contract's exact integer formula by [`docs/price_impact.py`](docs/price_impact.py):

```bash
python docs/price_impact.py     # prints the table, rewrites docs/price-impact.svg
```

---

## 4. Security model

### Slippage (and front-running)
Between signing and inclusion, other transactions can move the price — by accident or on purpose (front-running).
Every state-changing entry point takes a floor and reverts if the pool would give less:

| Function | Guard | Revert |
|---|---|---|
| `addLiquidity` | `minShares` | `SlippageExceeded(shares, minShares)` |
| `removeLiquidity` | `minAmountA`, `minAmountB` | `SlippageExceeded(amount, min)` |
| `swap` | `minAmountOut` | `SlippageExceeded(amountOut, minAmountOut)` |

Plus: a swap whose output rounds to 0 reverts (`InsufficientOutputAmount`), so dust trades can't silently donate.

### Re-entrancy
Tokens with transfer hooks (ERC-777 style) hand control to the receiver *in the middle* of the pool's function. If the
reserves were still the old ones at that moment, the receiver could swap again at the stale, better price.
Two independent layers close this:

1. **`nonReentrant`** (OpenZeppelin `ReentrancyGuard`) on every state-changing function: `addLiquidity`,
   `removeLiquidity`, `swap`, `sync`, `skim`. A nested call reverts with `ReentrancyGuardReentrantCall()`.
2. **Checks → Effects → Interactions:** in `swap` and `removeLiquidity` the reserves (and the share burn) are final
   **before** any token leaves the pool. Even without the guard, a call nested in an *outgoing* transfer would see the
   post-trade price. *Incoming* transfers (`transferFrom` in `swap` and `addLiquidity`) happen before the reserves are
   updated, so a token that calls the *sender* back is stopped by the guard alone.

Tested with a `CallbackToken` that calls the receiver back and a `ReentrancyAttacker` that tries to re-enter `swap`
from the callback of both `swap` and `removeLiquidity` — once letting the revert bubble up, once swallowing it with
`try/catch` (then the outer trade finishes, the second one never happens, and the books are exact to the wei).

### Share-inflation ("first depositor") attack
Classic attack on share-based vaults: be the first depositor with a tiny amount (1 share), then donate a huge amount
so one share becomes very expensive; the next depositor's shares round down to 0 or close to it, and the attacker
captures their deposit. Closed by:

- **`MINIMUM_LIQUIDITY`:** the first 1000 shares are minted to `DEAD` and can never be burned. To inflate the share price,
  the attacker has to donate to those 1000 dead shares as well — about 1000× more than they could steal.
- **Internal reserves:** a plain donation doesn't change the price at all; only `sync()` makes it count.
- **`minShares`:** the victim's transaction reverts instead of accepting fewer shares than expected.

`test_inflationAttack_isUnprofitable` runs the attack (attacker: 1 share, then donates `1e21` of each token and calls
`sync`): the victim keeps more than 99 % of their deposit, the attacker gets back less than 1 % of the donation.

### Donations and balance-based price manipulation
`reserveA` / `reserveB` are internal accounting, updated only by the amounts the pool itself moves. Sending tokens to
the pool directly does not change the price (`test_donation_doesNotMovePrice`). `sync()` (accept the donation into the
reserves — a gift to LPs) and `skim(to)` (send the excess out) are callable by anyone.

### Rounding always favours the pool
`getAmountOut` rounds down, `getAmountIn` rounds up, shares minted round down (and take the `min` of two ratios),
withdrawals round down. Result: no sequence of operations lets anyone extract value from the rounding, and the value of a
share never decreases (stateful invariant). Every multiplication happens before the division.

### Atomic failure
No `approve`, not enough balance, any failed check → the whole transaction reverts, nothing is half-done (tested).

---

## 5. Known limitations

- **Fee-on-transfer tokens are not supported.** The pool books `amountIn`, but receives less; reserves would exceed the
  real balance and the last LPs could not withdraw. (Uniswap V2 supports them by measuring `balanceOf` after the transfer.)
- **Rebasing tokens are not supported.** Balances change without transfers: a negative rebase makes the pool insolvent
  relative to its books, a positive one creates excess that anyone can `skim`.
- **Sandwich attacks:** `minAmountOut` is the only protection. A searcher can still front-run and back-run a trade right up
  to the user's slippage limit. There is no `deadline` parameter either, so a transaction can sit in the mempool and be
  executed much later (at a price still within `minAmountOut`).
- **Not a price oracle.** There is no TWAP; the spot price `reserveB / reserveA` can be moved within one transaction
  (or with a flash loan elsewhere). Other contracts must not use it as a price feed.
- **No flash swaps, no exact-output swap, no multi-hop routing, no protocol fee, no `permit` on the LP token.**
- **Educational code, not audited.**

---

## 6. Tests

```
test/
├── MiniAMM.t.sol             40 unit + fuzz tests
├── MiniAMM.invariant.t.sol    8 stateful invariant tests (2 suites)
├── handlers/AMMHandler.sol    random actions + independent reference model
└── mocks/                     MockERC20, CallbackToken (ERC-777-style hook), ReentrancyAttacker
```

**Unit tests** — `getAmountOut` on hand-computed values (`(100, 1000, 1000) = 90`, `(1000, 1000, 1000) = 499`,
`(500, 2000, 3000) = 598`, the spec example `362 644`, an 18-decimals case), dust output without revert, `quote`;
first deposit, `MINIMUM_LIQUIDITY` edge (`sqrt = 1000` reverts, `1001` works), proportional second deposit,
unbalanced deposits in both directions (the excess is **not** pulled), slippage and zero checks, events;
partial withdrawal, the **last LP** withdrawing everything (the pool keeps 500 A / 2000 B for the dead shares and still
trades), slippage, over-burning; swaps A→B (spec example, `k` grows to `4 001 091 600 000`) and B→A, `minAmountOut`
boundary, invalid token / zero recipient / empty pool / zero output; donations, missing approval / balance,
share-inflation attack, three re-entrancy attacks; `getAmountIn`, `sync`, `skim`.

**Fuzz tests**
- `getAmountOut(x, rIn, rOut) < rOut` for any inputs
- `getAmountOut(getAmountIn(y)) >= y`
- a swap round trip A → B → A never makes a profit
- deposit-then-withdraw never returns more than was deposited

**Invariant tests** (Foundry `invariant_`, 256 runs × depth 64, `fail_on_revert = true`)

The handler performs random swaps (both directions), deposits, withdrawals, donations, `sync` and `skim` from three
actors, and replays each one on a reference model written with the plain formulas. If the pool reverts where the model
says it must succeed (or the other way round), or returns a different number — even by 1 wei — the run fails.

| Invariant | |
|---|---|
| `invariant_kNeverDecreasesAfterSwaps` | swap-only suite: after **any** sequence of swaps `reserveA · reserveB ≥ k₀` |
| `invariant_swapsMatchReferenceModel` | swap-only suite: every output and both reserves equal the model to the wei |
| `invariant_poolMatchesReferenceModel` | reserves and total supply equal the model to the wei |
| `invariant_kNeverDecreasesOnSwaps` | `k` never drops on an individual swap |
| `invariant_shareValueNeverDecreases` | `k / totalSupply²` (value of a share) never goes down — rounding favours the pool |
| `invariant_poolIsSolvent` | `balanceOf(pool) ≥ reserve` for both tokens |
| `invariant_minimumLiquidityStaysLocked` | `DEAD` holds exactly 1000 shares; reserves never reach 0 |
| `invariant_supplyEqualsSumOfBalances` | every LP share is accounted for |

**Do the tests catch real bugs?** Three classic mistakes were planted one at a time (mutation testing):

| Planted bug | Tests that fail |
|---|---|
| Withdrawal rounds **up** | 7 — every invariant of the full suite (reference model, share value, solvency, …) and the rounds-to-zero unit test |
| `swap` sends tokens **before** updating reserves, without `nonReentrant` | 3 — all re-entrancy tests (the stale-price second swap goes through) |
| Price read from `balanceOf` instead of reserves | 7 — including the donation test (`65 380` B instead of `362 644`) |

---

## 7. Run it

Requires [Foundry](https://getfoundry.sh/).

```bash
git clone --recurse-submodules https://github.com/<your-username>/mini-amm.git
cd mini-amm
forge build
forge test                                  # all 48 tests (see the note below)
forge test --match-contract Invariant -vv   # invariant suites with the per-action call table
forge coverage --ir-minimum                 # coverage report
```

Note: recent Foundry versions (e.g. 1.10.1) count each invariant suite as one test, so the summary line says
`42 tests passed`: 40 unit and fuzz tests + 2 suites, which contain the 8 invariants.

Cloned without `--recurse-submodules`, or starting from the bare sources? Install the dependencies:

```bash
forge install foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts@v5.6.1
```

Compiler: Solidity 0.8.30 (pinned in `foundry.toml`); the contract itself compiles with any `^0.8.20`.

### Demo 1 — guided tour (no node needed)

```bash
forge script script/Demo.s.sol
```

Runs a whole story on Foundry's in-memory EVM and prints every number: Alice creates the pool, Bob adds liquidity
with too much B (the excess stays in his wallet), a trader swaps (`k` grows by the fee), price impact for small vs big
trades, a swap reverting on `minAmountOut`, a donation that doesn't move the price (then `skim`), both LPs withdrawing
(one share is worth more than at the start), and the pool still trading on the 1000 locked shares.

```
3. Trader swaps 150,000 A -> B
   without the 0.3% fee he would get: 545,454
   with the fee he gets             : 543,966
   k before: 9,000,000,000,000
   k after : 9,002,456,100,000  <- grew: the fee stays in the pool
```

### Demo 2 — a live local chain

Terminal 1 — start a local node:

```bash
anvil
```

Terminal 2 — deploy two test tokens and the pool, seed it with 1,000,000 A / 4,000,000 B
(Anvil's first dev account is pre-unlocked, so no private key is needed):

```bash
forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
  --unlocked --sender 0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266
```

On a fresh Anvil the addresses are always the same, so you can talk to the pool with `cast` right away:

```bash
POOL=0x9fE46736679d2D9a65F0992F2272dE9f3c7fa6e0
A=0x5FbDB2315678afecb367f032d93F642f64180aa3
B=0xe7f1725E7734CE288F8367e1Bb143E90bb3F0512
ME=0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266

cast call $POOL "reserveA()(uint256)"                                                       # 1000000
cast call $POOL "reserveB()(uint256)"                                                       # 4000000
cast call $POOL "getAmountOut(uint256,uint256,uint256)(uint256)" 100000 1000000 4000000     # 362644

cast send $POOL "swap(address,uint256,uint256,address)" $A 100000 362644 $ME --unlocked --from $ME
cast call $POOL "reserveA()(uint256)"                                                       # 1100000
cast call $POOL "reserveB()(uint256)"                                                       # 3637356

# slippage guard: asking for more than the pool can give reverts with SlippageExceeded(302279, 400000)
cast send $POOL "swap(address,uint256,uint256,address)" $A 100000 400000 $ME --unlocked --from $ME

# withdraw half of the LP shares
cast send $POOL "removeLiquidity(uint256,uint256,uint256)" 999500 0 0 --unlocked --from $ME
```

```
mini-amm/
├── src/MiniAMM.sol
├── test/…
├── script/Demo.s.sol, Deploy.s.sol
├── docs/price-impact.svg, price_impact.py
├── foundry.toml
├── LICENSE
└── .github/workflows/test.yml   CI: build + tests on every push
```

## License

[MIT](LICENSE)
