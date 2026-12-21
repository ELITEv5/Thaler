# Thaler (THLR)

A self-custodied CDP stablecoin on PulseChain. Lock PLS, borrow THLR against it,
repay to unlock. No admin key over any position, no pause, no blacklist, no fee
on transfer, and no supply held by anyone — every THLR in existence is somebody's
open debt.

> ### Status: unaudited. Treat it accordingly.
>
> These contracts have **not had a paid human audit**. They have had two rounds
> of automated adversarial review, 428 tests including fork tests against live
> PulseChain state, and stateful invariant campaigns — and two real defects were
> still found afterwards, by reading the code and by diffing it against its
> upstream reference. Neither was caught by the suite.
>
> The first deployment is deliberately capped at **50,000 THLR** of total debt.
> That cap is the safety mechanism, not the test suite. Do not put in more than
> you are willing to lose.

---

## How it works

Deposit PLS as collateral and mint THLR against it, up to a **150%** collateral
ratio. Interest accrues at **0.5%/year, simple**, through a global index that is
a pure function of time — so two identical positions always owe identical
amounts, regardless of how often either has been touched.

A position becomes liquidatable below **110%**. Liquidation is a Dutch auction:
the bonus paid to the liquidator opens at **2%** and rises to **5%** over three
hours, so the cheapest possible liquidation happens first and the borrower keeps
the difference. Anyone may liquidate, either with their own THLR or out of the
Stability Pool, which needs nothing from the caller but gas.

Two mechanisms hold the peg:

- **Redemption.** Anyone may hand in THLR and take collateral out of the riskiest
  vault at face value, for a fee starting at 0.5%. This puts a floor under THLR
  without depending on how deep any DEX pool happens to be, which is what makes
  the design size-independent.
- **The Stability Pool.** Depositors pre-commit THLR to absorb liquidations and
  receive the discounted collateral, plus interest revenue as auto-compounding
  yield.

Borrowers are held in a doubly-linked list ordered by risk, so finding the
riskiest position is O(1) rather than a scan.

## The oracle, and why it is the interesting part

PulseChain has no Chainlink. The price has to be built from the only thing the
chain has — its own DEX — and everything about the oracle follows from that one
constraint.

It takes a reserve-weighted median of TWAPs across five PulseX WPLS/stable pools
(at least **3** must qualify on depth), then moves the committed price through an
**asymmetric staircase**: bad news is admitted slowly (3% steps, 4-hour
confirmation) and good news quickly (10% steps, 30-minute confirmation). A
borrower is always quoted the more conservative of the committed and pending
prices, so manipulating the feed can only ever *tighten* their limit.

Further guards: a cumulative-drift check so many small steps cannot do what one
large step may not, a spot-divergence arm whose liquidation price is hard-clamped
to the committed TWAP, and a rolling 24-hour minimum of real pool depth that
caps system debt — so capacity rises on its own as PulseChain liquidity rises,
but flash-supplied depth buys nothing.

### There is no keeper, and that is deliberate

`poke()` is permissionless, has a 30-minute cooldown, and no keeper bot ships
with this protocol. A sparse caller is not a broken one: one call consumes up to
**12** missed periods, so somebody calling twice a day produces the same
committed price as somebody calling every half hour. Minting advances the oracle
too, and a liquidator is paid to walk the staircase down to their target.

If you build a front end, put `poke()` in it and show the price age next to it.
If incentives ever prove necessary, pay for pokes from a *separate* contract —
`poke()` needs no rights here, so an incentive wrapper can never endanger the
price.

## What is borrowed and what is new

This matters more than it sounds, because it tells you where the risk is.

**Borrowed, from references that have held real money:**

| Component | Source |
|---|---|
| Stability Pool product-sum accounting | Liquity `StabilityPool` |
| Risk-ordered vault list | Liquity `SortedTroves` |
| Global interest index | Maker `rate` / Compound `borrowIndex` |
| Redemption base rate and decay | Liquity |
| Conservative borrow price | Gearbox "Safe Price", Angle mint gate |

For these the question is not whether the algorithm works but whether this is a
faithful port of a *good revision* of it. That distinction is not academic: the
Stability Pool was ported from Liquity's 2021 code and inherited a precision bug
that Liquity itself fixed in March 2025, which could drive the pool's product `P`
to zero and make every later deposit unrecoverable. It is fixed here, and the
regression tests are in `test/StabilityPoolPort.t.sol`.

**New, with no prior art to lean on:** the entire oracle — the staircase, the
catch-up, the spot arm, the depth link, the community-poked update model — plus
the fee distribution path and the debt ceiling.

**All of this protocol's real risk is in that second list.** The closest
comparable protocol on PulseChain prices its collateral with a staked-reporter
oracle and treats a DEX feed as the emergency path. This inverts that: the DEX
feed is the only path. That is a considered trade — reporter networks have their
own failure mode, and a Liquity fork on the ETHW chain was drained for trillions
when its primary feed went quiet and a fake price was reported through its
fallback — but it is a trade, and the oracle is the attempt to make the DEX route
survivable. Nobody has run this design in production anywhere.

## Contracts

| File | Runtime | Role |
|---|---|---|
| `src/Thaler.sol` | 11,815 | the ERC20 + EIP-2612. Mint and burn only by the linked vault; cannot burn an unapproved balance |
| `src/ThalerOracle.sol` | 15,263 | WPLS/USD from five PulseX pools; reserve-weighted median of TWAPs, asymmetric staircase |
| `src/ThalerVault.sol` | 23,300 | borrowing, liquidation, Stability Pool, redemption |
| `src/ThalerSortedVaults.sol` | 3,122 | borrowers ordered by risk; `getLast()` is the redemption target |
| `src/ThalerLens.sol` | 9,784 | read-only helpers. Holds no state, has no privileges, cannot move a token |
| `src/VaultLinked.sol` | — | the bootstrap-window state machine shared by token and oracle |

### The deployer key, and what it cannot do

For 90 days after deployment the deploying key may repoint the vault, under a
seven-day timelock, and may raise the debt ceiling up to a permanent hard
maximum. It loses both powers when the window closes, whether or not anyone acts.
It can be surrendered early by calling `seal()`.

It is **never** an admin key over supply. It cannot mint, cannot burn, cannot
pause, cannot blacklist and cannot touch anybody's position. Unlimited minting by
the linked vault is unavoidable in any CDP; the timelock and the expiring window
are a mitigation, not a cure. Judge the vault in production before the window
shuts.

## Building and testing

Requires [Foundry](https://getfoundry.sh). PulseChain does not support `MCOPY`,
so the EVM version is pinned to **shanghai** — never cancun.

```bash
git clone --recursive https://github.com/ELITEv5/Thaler
cd Thaler
forge build
forge test
```

Fork tests against live PulseChain pools (skipped without an RPC):

```bash
forge test --match-contract ForkPulseChain --fork-url https://pulsechain-rpc.publicnode.com -vv
```

Invariants are configured at 256 runs × depth 64. **Run each invariant suite
alone as well as together** — a shared handler can mask a property that fails in
isolation, and vary `--fuzz-seed`, because a single seed passing proves very
little.

## Integrating

Three things will bite a front end that does not expect them:

1. **Insert hints.** `depositPLS`, `mint` and friends take `prevHint`/`nextHint`
   for the sorted list. Compute them with `findInsertPosition`; the list reverts
   `HintRequired` past 256 search steps, so passing `address(0)` only works while
   the list is small.
2. **Poke and mint are two transactions.** `isUXSafe()` is evaluated *before* the
   oracle advances, so a stale price must be refreshed in its own transaction
   first.
3. **Offer `clearAuctionClock`.** A vault that recovered because the price rose
   still carries a liquidation clock until somebody clears it. It is
   permissionless and idempotent, and leaving it uncalled costs the borrower up
   to 3% of collateral in excess liquidation bonus.

## Licence

MIT.
