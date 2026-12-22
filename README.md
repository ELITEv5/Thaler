# Thaler (THLR)

A self-custodied CDP stablecoin on PulseChain. Lock PLS, borrow THLR against it,
repay to unlock. No admin key over any position, no pause, no blacklist, no fee
on transfer, and no supply held by anyone — every THLR in existence is somebody's
open debt.

> ### Status: unaudited. Treat it accordingly.
>
> These contracts have **not had a paid human audit**. They have had three
> rounds of automated adversarial review, 459 tests including fork tests against
> live PulseChain state, and stateful invariant campaigns — and every round
> found real defects the suite had not. The third round found an oracle that
> inflated its first TWAP by 180x after a quiet pool, and a liquidation path
> that could be starved by the shape of the vault list. Both are fixed and both
> now have regression tests. The pattern matters more than the individual bugs:
> a passing suite has coexisted with every defect found so far.
>
> The first deployment is deliberately capped at **50,000 THLR** of total debt.
> That cap is the safety mechanism, not the test suite. Do not put in more than
> you are willing to lose.

---

## How it works

Deposit PLS as collateral and mint THLR against it, up to a **150%** collateral
ratio. Interest accrues at **1%/year, simple**, through a global index that is
a pure function of time — so two identical positions always owe identical
amounts, regardless of how often either has been touched.

One consequence of simple interest worth stating plainly, because the contract
is immutable and cannot be corrected later: **the index runs from protocol
genesis, so a fixed coefficient is not a fixed APR.** The effective first-year
rate on a loan opened `t` years after genesis is `r / (1 + r*t)` — 1.00% at
genesis, 0.91% in year ten, 0.83% in year twenty, 0.67% in year fifty. The
decay is slow enough to be a rounding error over any realistic horizon, and
fixing it would mean exponential compounding that the contract has no room
left for, but it is a real property and nobody should discover it later from
the arithmetic.

A position becomes liquidatable below **110%**. Liquidation is a Dutch auction:
the bonus paid to the liquidator opens at **2%** and rises to **5%** over three
hours, so the cheapest possible liquidation happens first and the borrower keeps
the difference. Anyone may liquidate, either with their own THLR or out of the
Stability Pool, which needs nothing from the caller but gas.

Two mechanisms hold the peg:

- **Redemption.** Anyone may hand in THLR and take collateral out of the riskiest
  vault at face value, for a fee starting at 0.5%. This is what stops arbitrage
  from depending on THLR's own DEX depth: a redeemer never has to sell THLR into
  its pool, so the mechanism does not get weaker as THLR's float grows.
  It is **not** an unconditional dollar floor. What a redeemer receives is PLS
  at the protocol's price, and turning that into dollars still needs an external
  market. The fee rises with redemption volume to a 10% cap, the walk skips any
  vault already under the 110% liquidation threshold, and if the protocol's
  price sits above the market's the redemption is worth less than its face
  value. Read it as removing one specific dependency, not as a guarantee.
- **The Stability Pool.** Depositors pre-commit THLR to absorb liquidations and
  receive the discounted collateral, plus interest revenue as auto-compounding
  yield.

Borrowers are held in a doubly-linked list ordered by risk, so finding the
riskiest position is O(1) rather than a scan.

### What a Stability Pool depositor actually earns

**There is no advertised rate, and the interest share is not an APY on your
deposit.** Interest is charged at 1%/year on *total debt*; a quarter of it is
retained against losses until `lossReserve` reaches 5% of debt, after which
depositors take all of it. So the interest arm pays:

```
0.75% × (totalDebt / totalStabilityDeposits)   per year
1.00% × (totalDebt / totalStabilityDeposits)   once the reserve is capped
```

That ratio is the whole story and it cuts both ways. A pool half the size of
total debt earns 1.5%/yr from interest; a pool twice the size earns 0.375%.
Deposits are not capped, so nothing stops the pool growing until the interest
share is negligible — a depositor's return falls as other depositors arrive,
which is the opposite of how a quoted rate behaves.

The interest arm is also not the main one. **The real return is the
liquidation discount**: absorbing a liquidation hands depositors collateral
worth 2–5% more than the debt it cancels, scaled by how long the position sat
undercollateralised. That is episodic rather than continuous, it depends
entirely on there being liquidations to absorb, and it is only a gain if the
collateral is worth what the oracle says it is.

And depositors are the ones who absorb a loss first. A deposit shrinks every
time it offsets debt; in an orderly liquidation the collateral received more
than covers it, and in a disorderly one it does not. See *Who absorbs a loss
the collateral cannot cover?* below — the pool is the first line, not a
protected tranche. While the pool is empty, revenue accrues to `surplusBuffer`
and is swept to whoever deposits next.

None of this is a projection. It is the arithmetic the contract performs, and
the inputs — debt, deposits, liquidation frequency — are not knowable in
advance.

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
while flash-supplied depth buys nothing, because adding liquidity cannot raise a
minimum. The converse is the honest caveat: a rolling minimum over periodic
samples does not prove liquidity was continuously available *between* samples,
and it says nothing about what executing against that depth would cost in a
stressed market. It is a bound on the obviously-too-large, not a measurement of
withdrawable liquidity, which is a further reason to keep the hard ceiling low.

The five pools are also less independent than their count suggests: every one is
quoted against a **bridged** stablecoin, so they share bridge and peg risk. Five
pools protect against one pool being manipulated. They do not protect against
the dollar references moving together.

### Scale before you divide

Three of the five pools quote against a **6-decimal** stablecoin (USDC twice,
USDT); the other two against 18-decimal DAI. A price derived by dividing the raw
stable reserve by the WPLS reserve and rescaling the quotient afterwards is
destroyed for the 6-decimal pools: at PLS prices around `1e-6` USD that quotient
is a single digit, so the pool can only report whole multiples of `$0.000001`.

That was this oracle's behaviour until it was found during deploy preparation.
The live median read **$0.000004000** against a true **$0.000004899**, because
the two quantised pools that qualified on depth carried a majority of the
weight. The gap has two correct statements and they are not the same number:
the reported price was **18.3% below** the true one, and the true one was
**22.5% above** what was reported. Both widen as PLS moves away from a
`$0.000001` boundary and reset when it crosses one.

Taking the first of those: a price 18.3% below the truth understates every
collateral ratio by 18.3%, so a vault at a genuine **134.7% reads as 110%** and
is liquidatable.

Both price paths now carry the decimal scale **into the numerator, before the
division** — `_spotMedian` reuses the depth figure it already computed, and
`_tryTWAP` folds `10**(18 - decimals)` into its `mulDiv`. The helper that
rescaled afterwards has been deleted rather than left available.

Two things let this live through fourteen review rounds, and both are worth
naming:

- **Every oracle fixture used an 18-decimal stable.** `MockERC20(18)`, in all of
  them, three with the variable literally named `stable18`. A bug that scales
  both sides of a comparison equally is invisible to a uniform fixture.
  `test/StableDecimals.t.sol` exists to close that, and leads with the
  mixed-decimal case because production is mixed.
- **The cross-check compared against the contract this one was ported from.**
  It demanded agreement within 2% with a live oracle and got agreement *to the
  wei* — on a ratio that cannot divide evenly. That exactness was the evidence,
  and the test read it as reassurance. Exact agreement between a port and its
  original is one implementation agreeing with itself.

The fork suite now computes the weighted median independently and requires the
oracle to return exactly it, and a second test requires Thaler to **disagree**
with the reference oracle — so nobody later "fixes" this back to match the live
value.

### The freshness cutoff is 15 minutes, and that number was measured

A pool counts toward the median only if it holds at least $10,000 of
stable-side depth **and** traded within `MAX_TWAP_PAIR_AGE`. At least three
must qualify. That cutoff was originally 5 minutes, which measurement showed
was inside the pools' normal quiet band:

| Cutoff | Blocks with a usable quorum | Longest gap |
|---|---:|---:|
| 5 min (original) | 42–52% | 7–10 min |
| **10 min** | **100%** | — |
| 15 min (chosen) | 100% | — |
| 30 min | 100% | — |

At 5 minutes the oracle could only update about half the time. 10 minutes is
the smallest cutoff that reaches full availability on the three deep pools
alone; **15 minutes is that with margin** for quieter periods than the ones
sampled, and still well inside the 1-hour median-staleness limit.

The reason a loose cutoff is safe is worth stating, because it is
counter-intuitive: **this parameter cannot deter a manipulator.** Manipulating
a pool means trading it, and trading it resets the pool's clock to zero — an
attacker's pool is always maximally fresh. The cutoff only ever excludes pools
nobody is attacking. Manipulation resistance comes from the depth floor, the
reserve-weighted median, the staircase, the drift check and the conservative
borrow price; none of them involve this number. What it really bounds is how
*old* a quiet pool's last executed price may be, which is a lag bound — and the
failure it was causing was worse than the lag it prevented, because with no
quorum the staircase does not step at all.

Two structural facts remain regardless of the cutoff:

- USDC v2 holds roughly $9,700 against the $10,000 depth floor, so it is
  already permanently excluded. Four pools, not five.
- This is not fixable by choosing different pools. Both PulseX factories were
  checked for every WPLS/stablecoin pair; these five are the only ones with any
  depth, the sixth holding $1,164.
- In a PLS crash the stable-side reserve *falls*, because selling PLS into a
  pool removes stablecoins from it — so marginal pools drop under the depth
  floor exactly when the oracle most needs to move. That adverse correlation is
  the one to think hardest about.

### There is no keeper, and that is deliberate

`poke()` is permissionless, has a 30-minute cooldown, and no keeper bot ships
with this protocol. A sparse caller is not a broken one, but sparseness has a
hard limit: a single call applies at most **12 matured** 30-minute step
periods. What it cannot consume is **not lost** — `lastStepTime` advances only
by the periods actually used, so the remainder is still owed and the next call
takes it. Sparse calling defers movement rather than destroying it.

Two qualifications on that, both real:

- Draining a long backlog needs several calls, because of the 12-step cap.
- Call frequency still changes *which* prices get observed — when the TWAP
  window is read, when a confirmation starts, and whether a target is
  superseded or recovers before it is ever reached. The equivalence is a
  property of the staircase, not of the whole oracle.

**`poke()` is a backstop, and activity usually makes it unnecessary — but
only usually.** `getPriceWithTimestamp()` is vault-only and non-view, so
minting, withdrawing collateral and the TWAP branch of liquidation can advance
the oracle as a side effect, on a 60-second gate rather than the 30 minutes
`poke()` must wait. Three caveats, all of which matter:

- **A reverted operation preserves no update.** The oracle advance is part of
  the transaction, so a liquidation that reverts leaves the price exactly where
  it was.
- **Spot-mode liquidations bypass the refresh entirely.** When the
  spot-divergence arm is armed, `_liquidationPrice()` takes a `view` branch and
  returns before ever reaching `getPriceWithTimestamp()`. That is precisely the
  stressed condition in which you would most want the oracle advanced.
- **The 60-second gate permits an update; it does not schedule one.** Nothing
  guarantees anybody transacts.

So the honest statement is that successful vault operations *can* advance the
oracle on eligible paths, and permissionless `poke()` remains available when
other activity does not. Steps mature on their own clock regardless, and a
single call applies up to twelve of them, so nobody can rush the staircase
either way. A front end should show the price age and make `poke()` a one-click action
whenever it gets large.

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

## When it goes wrong

Two questions deserve a straight answer before anybody lends this protocol
money, because both have answers that are worse than the happy path.

### How fast can it recognise a crash?

A vault opened at exactly 150% is liquidatable after a **26.7%** fall in PLS and
underwater after **33.3%**. That is not much room, and the oracle admits bad
news deliberately slowly, so the two have to be read together:

Every row below is measured from the moment the oracle **first observed** the
move, which is itself later than the market's — it needs a fresh quorum of
pools and a TWAP read before any clock starts.

| From first observation | Steps matured | Committed price | Liquidation price |
|---|---|---|---|
| 0–90 min | 0, confirming | unmoved | unmoved |
| 90 min | 0, confirming | unmoved | **−15%** (spot arm opens, clamped) |
| 4 h (confirmation ripens) | **1** | −3.0% | −17.6% |
| 6 h | 5 | −14.1% | **−27.0%** ← a 150% vault becomes liquidatable |
| 9.5 h | 12 (per-call cap) | −30.6% | −41.0% |

The step count is `((now − base) / 30 min) + 1`, so **exactly one step has
matured at the four-hour mark** — twelve is the cap on a single call, not what
is waiting when the confirmation ripens. The twelfth matures five and a half
hours after that. An earlier version of this table claimed −41% at four hours;
it was wrong by about seven hours.

So a vault opened at exactly 150% is not liquidatable until roughly **six hours
after the oracle sees the move**, and only because the spot arm contributes
most of that. Without the spot arm — a grind of under 5% divergence rather than
a crash — it takes until the eleventh step, around **nine hours**.

Against a 33% move inside a few hours, which PulseChain has done, that is not
fast enough and the position goes underwater. The staircase buys
protection-from-wicks and pays for it in exposure-to-genuine-crashes. The low
debt ceiling is what bounds the cost of being wrong about the trade; nothing
else does.

The poke is the load-bearing assumption. Nobody is paid to make it on a
schedule — but the first liquidator is paid to make it, because the walk down
is what makes their target liquidatable, so the incentive appears exactly when
it is needed. That is reasoning, not evidence. It has never been tested with
real money at risk.

### Who absorbs a loss the collateral cannot cover?

Plainly: **nobody is obliged to, and until somebody volunteers the loss sits as
unbacked THLR.**

When a liquidation leaves debt with no collateral behind it, the vault records
it in `badDebtAccumulated` and stops pretending the position exists. From there:

- **`lossReserve` is spent first.** A quarter of all realised interest is
  retained here rather than paid to depositors, up to a cap of 5% of
  outstanding debt, after which the whole fee goes to depositors again. It is a
  separate balance from `surplusBuffer` for one specific reason:
  `sweepSurplusToPool()` is a permissionless drain, so a reserve kept in the
  buffer would be handed to depositors by any passer-by.
- **The cap is zero below 100 THLR of system debt.** 5% of debt is less than
  `MIN_DEBT` once debt falls under 100 THLR, and a cap smaller than the
  smallest allowed position cannot be settled around: the borrower could
  neither repay partially (the remainder would be under `MIN_DEBT`) nor close
  (which wants the whole debt). So the cap collapses to zero there, which also
  stops accrual. Deliberate, and stated because it is a real discontinuity: a
  protocol below 100 THLR of debt keeps no reserve at all.
- **But a one-way reserve would be a trap, so there is a valve.** Interest is
  minted the moment it is owed, which means supply always equals debt — so any
  token held somewhere unreachable is a token some borrower needs and cannot
  get. A reserve whose only exit was burning against bad debt would leave the
  system permanently short of settling its own performing debt by exactly the
  reserve, and the last borrowers could never clear their positions at any
  price. `releaseExcessReserve()` is permissionless and hands back whatever
  exceeds the cap: as debt is repaid the cap falls with it, the excess is
  returned, and the remaining debt becomes settleable. Repeated, that
  converges on zero debt and zero reserve. What it can never touch is the
  portion the cap still justifies.
- `surplusBuffer` is applied next. The buffer only fills from interest
  collected while the Stability Pool is **empty**, and is swept to depositors
  once there are any, so it is money in transit rather than a reserve.
- `settleDebt` and `clearBadDebt` let anyone retire the remainder voluntarily.
  Neither is profitable; they are cleanup, not arbitrage.

Liquity's answer is to redistribute the shortfall across remaining borrowers,
and Liquid Loans does the same on this chain. Thaler assigns *covered* losses
to depositors, as fees they would otherwise have been paid.

### The policy for a loss beyond the reserve

Stated precisely, because it is the part a holder most needs to understand and
the part most easily glossed. Each answer below is exercised by
`test/LossPolicy.t.sol` — including redemption while an uncovered loss is
outstanding — though no test suite can establish how this behaves at scale
under real stress.

**Whose claims stay enforceable?** All of them. Nothing is cancelled, nothing
is written down, and no balance is touched. Borrowers keep full claim on their
own collateral: repayment and `closeVault()` work exactly as before, and a loss
in somebody else's position cannot trap a solvent borrower. Stability Pool
depositors are unaffected. What changes is not who may claim, but how much
there is to claim against.

**How do repayment and redemption behave?** Repayment is unchanged.
Redemption keeps its ordinary pricing, fee and eligibility rules throughout —
it pays in collateral at the protocol's price, charges a fee of 0.5% to 10%,
skips vaults below the liquidation ratio, and requires a live oracle. So
redemption does **not** pay face value, and total borrower debt is **not** the
same quantity as currently redeemable capacity.

What a loss changes is not how a redemption behaves but how much there is left
to redeem against: recording bad debt deletes the debt and leaves the tokens.
**There is no pro-rata loss-sharing mechanism. Holders remaining once the
available redemption capacity is exhausted bear the residual shortfall.** No
queue, no haircut, no priority — it is settled by who acts first.

**What backing can a holder expect?** Below par, by the loss, until somebody
retires it. The system's supply no longer has debt behind all of it. Note that
individual positions are *checked* at 150% on the way in and liquidatable
below 110% — they are not guaranteed to stay above water, which is the whole
reason bad debt can arise in the first place. `settleDebt` and `clearBadDebt` let anyone retire the
shortfall voluntarily, and `lossReserve` does so automatically as it accrues.
Neither is profitable. Nobody is obliged.

That is a weaker answer than redistribution, and deliberately so —
redistribution can cascade, turning one insolvency into several — but it should
be read as what it is: **the loss is not allocated, it is raced for.** The debt ceiling is a **borrowing
admission limit**, and nothing more. It is checked in exactly one place — when
new debt is minted — so it bounds neither the cumulative total of losses over
the protocol's life (debt repaid and re-borrowed passes the same check again)
nor even the outstanding total at a given moment, because accrued interest
grows existing debt without any ceiling check at all.

**And it is emphatically not a cap on what is at risk.** Collateral deposits
are not capped by it: `depositPLS` and `depositWPLS` check only
`MIN_ACTION_AMOUNT`, so any amount of PLS can be deposited against a vault
whatever the ceiling says, and vaults may be over-collateralised far beyond
150%. Stability Pool deposits are not capped either. What is exposed to a
failure of this protocol is **the collateral and the deposits people actually
put in**, which is unbounded by any parameter here and not knowable in advance.
A low debt ceiling limits how much THLR can be created; it does not limit how
much value can be lost. Anyone reasoning about launch risk from the ceiling
figure is reasoning about the wrong number. That is a deliberate choice
(redistribution can cascade, turning one insolvency into several) but it is a
weaker answer, and it remains the largest open question in the design.

### Residue, and why the pool needed a settlement rule

Each fee distribution grows `totalStabilityDeposits` by the whole fee while
growing depositors' compounded claims by a *floored* share, so a few hundred
wei of unowned residue is left behind every time. Once any depositor has fully
withdrawn, the recorded balance is therefore permanently non-zero while nobody
can claim a wei of it.

Six call sites used `deposits == 0` to decide whether there was anybody to pay.
That residue made the test read "yes", and revenue was credited to a pool with
no claimants — which destroys it. **Measured: 1,000 wei of residue absorbed 75
THLR of a year's interest, with nothing reaching the buffer.** That is an
ordinary-operation leak, not a wind-down corner; it fires the first time a lone
depositor leaves. Those sites now require `MIN_PAYABLE_POOL`.

Residue also needed an owner, because supply always equals debt — so a token
nobody can claim is debt nobody can repay, and the last borrower's position can
be neither repaid below `MIN_DEBT` nor closed. `stabilityDepositorCount`
over-counts by construction, so zero is *proof* that nothing in the pool is
claimable rather than an inference, and `absorbPoolResidue()` settles a
provably claimless balance into `surplusBuffer`, where it is reachable. It can
never take a wei from a depositor who still exists.

`test_ASoleBorrowerCanCompletelyExit` now drives a complete exit: zero debt,
zero reserve, nothing stranded, collateral returned, by a finite sequence of
permitted calls with no fresh borrowing and no manufactured bad debt.

Absorbing residue also has to clear the pool's carried error terms, because
**the residue and those terms are the same undistributed value seen twice.**
Each distribution floors what it hands depositors; the shortfall stays in
`totalStabilityDeposits` as residue and its fractional part stays in the
offset. Settle one and keep the other and you credit it again — measured at
40,749 wei of credit that does not exist, which is small in value and total in
effect, because the next withdrawal then underflows and cannot complete at all.
The one ordinary-shrink scenario that has been tried stays clean —
`PoolShrinkTest` drives the deposit base down a billion to one through
ordinary withdrawals and claims stay inside the balance, because there the
residue is still present to cover the offset. That is one scenario, not a
proof: it does not establish that the rounding is safe across every supported
lifecycle, and nobody should read it as one.

A full-pool wipe clears the depositor count, since every claim is zero at that
instant and no depositor has to return to say so — otherwise the count would
stay high for ever and residue could never be settled again. Collateral gains
are untouched by it: they live in `stabilityPoolCollateral` against each
depositor's snapshot, and `absorbPoolResidue()` cannot reach them.

**Membership is scoped to the epoch, and that is load-bearing.** A wipe zeroes
the count while leaving every individual record standing, so afterwards a
stale record proves nothing about the present. Deciding membership by reading
it silently fails to count a genuine new depositor — the count then reads zero
with real money in the pool, and absorption takes it. Guarding the decrement
with `count > 0` prevents an underflow and establishes nothing about who is
owed. `countedEpoch` makes counting idempotent within an epoch, and uncounting
possible only for a membership that epoch actually holds.

Be clear about what the reserve does and does not do. It accrues at 0.25% of
debt per year, so **it is not a backstop in year one** — at the 50,000 THLR
launch ceiling that is 125 THLR a year against events that run to hundreds. It
is a mechanism that exists and is accruing before the ceiling is ever raised,
which is a different and more modest claim. Until it is large, the thing
actually bounding the loss is the debt ceiling.

There is also a reason to lean toward a *larger Stability Pool* rather than a
larger reserve. At a required depositor return `y`, the pool settles near
`(rate x poolShare) / y` of total debt, so the interest rate is partly a
decision about **how much Stability Pool the system can rent**. A deeper pool
absorbs losses *before* they become bad debt at all, which is better than
paying for one afterwards. That is why the cut is 25% rather than half: it is
sized to leave the pool bigger than a 0.5% rate paid in full, not merely as
big.

Two honest limits on that argument, because it is weaker than it first looks.
It does not *dominate* a reserve: pool deposits can be withdrawn and a reserve
cannot, and no amount of pool depth removes collateral losses or the oracle's
delay in recognising them — the pool can only absorb what it is deep enough to
absorb, at a price the oracle was late in setting. And the formula is an
interest-only approximation that ignores liquidation outcomes and redemption
income, so it is a way of thinking about the trade, not a prediction that a
75/25 split buys any particular pool size.

## What you are trusting

No lending contract is trustless just because it is immutable. Thaler's code
cannot be changed and has no admin over supply, but it still has to get a price
from somewhere, and that is where the trust went. Stating it in one place
rather than scattered through the sections above:

**1. Pool liquidity is real and continuously available.** The debt ceiling is
capped by a rolling 24-hour *minimum* of stable-side depth, which is a deliberate
choice — flash-supplied liquidity cannot raise a minimum. What it does not prove
is that the depth existed *between* samples, or what executing against it would
cost in a stressed market. It bounds the obviously-too-large; it does not measure
withdrawable liquidity. And the correlation runs the wrong way: selling PLS into
a pool removes stablecoins from it, so marginal pools fall under the $10,000
depth floor exactly when the oracle most needs to move.

**2. The reference stablecoins hold their pegs.** Every qualifying pool quotes
WPLS against a *bridged* stablecoin. Five pools defend against one pool being
manipulated. They do not defend against the dollar references moving together,
and a bridge failure or depeg on the stable side moves all of them at once, in
the same direction, with no disagreement for the median to reject. This is the
assumption with the least mitigation behind it.

**3. Somebody observes the price.** `poke()` is permissionless and nobody is
paid to call it on a schedule. The argument that it gets called anyway is an
incentive argument — the first liquidator is paid to walk the staircase down to
their target — and incentive arguments are reasoning, not evidence. This one has
never been tested with real money at risk. Borrowing and collateral withdrawal
also advance the oracle, which helps, but only while there is activity.

**4. The response timing is survivable.** The staircase admits bad news over
hours by design. Section "How fast can it recognise a crash?" above puts numbers
on it: roughly six hours from first observation before a vault opened at 150%
becomes liquidatable, against a chain that has moved 33% in less. The staircase
buys protection from wicks and pays for it in exposure to genuine crashes. The
debt ceiling is what bounds the cost of being wrong about that trade. Nothing
else does.

### What it does not depend on

Worth naming the other side, because it is the reason for the four above. There
is no reporter network to trust and no staked oracle whose dispute window has to
be waited out. The alternative exists on this chain — PulseChain has a
Tellor-derived reporter oracle, and the closest comparable protocol, Liquid
Loans, is a Liquity fork whose audit describes a "fetch caller" price path, so
it is reasonable to read it as reporter-based rather than pool-derived.

There is no upgradeable feed proxy and no aggregator configuration that someone
else maintains and can change; a Chainlink
integration, where one exists, is a dependency on maintained external
infrastructure, and that dependency is normally worth having, but it is a
dependency. There is no admin key over supply, no pause, no blacklist.

That is a trade, not a victory. Thaler relocated the dependency from a
reporting network onto the four things above. Whether that is the better trade
depends on which failure you think is likelier, and this README is not the right
place to claim it is settled.

## Contracts

| File | Runtime | Role |
|---|---|---|
| `src/Thaler.sol` | 11,815 | the ERC20 + EIP-2612. Mint and burn only by the linked vault; cannot burn an unapproved balance |
| `src/ThalerOracle.sol` | 15,257 | WPLS/USD from five PulseX pools; reserve-weighted median of TWAPs, asymmetric staircase |
| `src/ThalerVault.sol` | 24,138 | borrowing, liquidation, Stability Pool, redemption |
| `src/ThalerSortedVaults.sol` | 3,122 | borrowers ordered by risk; `getLast()` is the redemption target |
| `src/ThalerLens.sol` | 9,883 | read-only helpers. Holds no state, has no privileges, cannot move a token |
| `src/VaultLinked.sol` | — | the bootstrap-window state machine shared by token and oracle |
| `src/ThalerMetadata.sol` | — | the brand mark as a base64 data URI, `pure`, inlined into the token |

Figures are `forge build --sizes` runtime bytes at the commit that last changed
them; re-read them rather than trusting this table.

`ThalerVault` is within **438 bytes** of the 24,576-byte limit. The settlement
work below consumed most of the headroom it had, so the vault is effectively
full: the next change to it needs something removed first. That constrains
this implementation — it is not an argument that no other design would fit.

### The deployer key, and what it cannot do

For **one year** after deployment the deploying key may raise the debt ceiling,
up to a permanent hard maximum fixed at construction, each raise behind a
seven-day timelock. It loses that power when the window closes, whether or not
anyone acts, and can surrender it early with `sealDebtCeiling()` on the vault.
Note that **both directions end together**: `lowerDebtCeiling()` is gated on
the same `ceilingFrozen()` check, so once the window shuts or the ceiling is
sealed, the figure is fixed and cannot be reduced either.
(`seal()` is a different thing: it lives on the token and the oracle, and fixes
their vault pointer.)

**Why a year rather than a quarter.** Whatever `debtCeiling` holds when the
window shuts is frozen for ever — no raise, no lowering — and the token's vault
pointer is permanent from the first mint, so outgrowing that number later means
a new token, split liquidity, and every holder's trust reset. A short window
does not make that decision better informed; it forces it onto three months of
evidence. Against that, a short window gives users an **earlier and
enforceable** commitment to fixed limits, which a long one does not: sealing
early is the deployer's choice, and nobody can compel it. That is a real cost
and it is a trade, not a free option — the asymmetry is only that a long window
*can* become a short one while the reverse is impossible.

What it does cost is that users must tolerate the deployer holding the raise
power for longer. That cost is bounded, and the bounds are worth stating:
raising the ceiling is **not** a minting power — it only permits more borrowing
against collateral at 150% — every raise is visible for seven days before it
can land, lowering stays available throughout, and the oracle's own
depth-derived cap still binds independently of any of it.

The **bootstrap window** governing the token's and oracle's vault pointer is a
separate 90 days and is deliberately left short, because repointing a price
feed is a sharper power than widening a limit.

Repointing the vault is narrower than that window suggests, and deliberately so:

- **The token's vault is fixed at the first mint, permanently.** Not timelocked
  — forbidden. Repointing the token would revoke the old vault's permission to
  burn, and burning is how a borrower repays, so every open position would be
  left unable to repay and unable to recover its collateral. Notice does not
  help when the thing being removed is the exit itself.
- **The oracle's vault pointer** can be moved freely until the oracle has served
  its first price, and after that under a seven-day timelock while the window is
  open. Repointing a price feed takes nothing from anybody, because positions
  are held by the vault.

The practical consequence: **once the first THLR exists, the vault that controls
it cannot be replaced.** Judge the vault before anyone borrows, not during the
bootstrap window.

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

## Deploying

[`DEPLOY.md`](DEPLOY.md) is the runbook: pre-flight checks, which parameters are
immutable, the abort conditions, and what to do after the broadcast. Read it
before running the script, because two things in a Thaler deployment cannot be
taken back — the token's vault pointer is permanent from the first mint, and the
oracle's founding price is the spot median of the block the deploy lands in.

There is **no pause function**. A defect found after launch is lived with.

## Integrating

Four things will bite a front end that does not expect them:

1. **Insert hints.** `depositPLS`, `mint` and friends take `prevHint`/`nextHint`
   for the sorted list. Compute them with `findInsertPosition`; the list reverts
   `HintRequired` past 256 search steps, so passing `address(0)` only works while
   the list is small.
2. **Poke and mint are two transactions.** `isUXSafe()` is evaluated *before* the
   oracle advances, so a stale price must be refreshed in its own transaction
   first.
3. **`liquidateFromStabilityPool` takes hints too.** Its signature is
   `(user, prevHint, nextHint)`. A *partial* offset leaves the vault in the
   list at a safer position and has to walk there; `address(0), address(0)` is
   fine for ordinary lists, but a densely packed one will revert
   `HintRequired` without a hint. Compute it from the vault's predicted
   post-offset ratio.
4. **Offer `clearAuctionClock`.** A vault that recovered because the price rose
   still carries a liquidation clock until somebody clears it. It is
   permissionless and idempotent, and leaving it uncalled costs the borrower up
   to 3% of collateral in excess liquidation bonus.

## Licence

MIT.
