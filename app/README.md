# thaler.cash

A single self-contained HTML file. No build step, no package manager, no
framework. Open `index.html` and it works, which is what lets it live on IPFS
behind a domain that can be moved.

## Run

```sh
python3 -m http.server 8777 --bind 127.0.0.1   # from this directory
```

Then open http://127.0.0.1:8777/. Reads come from a public PulseChain RPC and
work with no wallet connected; writes need an injected wallet on chain 369.

## Rules it follows

**Amounts are BigInt end to end.** Input strings go through `ethers.parseUnits`
and never become a JavaScript number. Display formatting converts to Number at
the last possible moment and only for rendering.

**Every write simulates first.** `staticCall` runs before `send`, and a
simulated revert aborts with the decoded reason and nothing sent. The revert
you would have paid for is shown for free.

**Insert hints are `(0, 0)` deliberately.** `ThalerVault._syncList` substitutes
the node's current neighbours when both hints are zero, which is the best
starting point for a short search, and the sorted list reads the NICR back
itself rather than trusting a hint. Computing hints off-chain would add a
failure mode and buy nothing.

**Approvals are disclosed as allowances.** Closing a vault approves the debt
plus 0.1% + 1e-6 THLR, because interest accrues between approval and
execution. That buffer is an allowance ceiling, not an extra payment.

**Deposit-and-borrow is one transaction.** `depositAndMintPLS` locks PLS and
mints THLR at `AUTO_MINT_RATIO` (155%) in a single call, and the Borrow tab
computes the exact amount the contract will mint &mdash; `collateralUSD * 100 / 155`
&mdash; so the figure on screen is the figure you get, not an estimate.

**The preview states the consequence before a wallet is connected.** An
unconnected visitor is a vault with no collateral and no debt, so the maths
still runs. Seeing what 2,000,000 PLS returns should not require connecting.

**Preview warns on the gates the contract enforces**, before you spend gas:
debt under `MIN_DEBT`, ratio under the 150% floor, and deposits larger than
the wallet holds once gas is allowed for. Each was checked against a live
`eth_call` &mdash; a 300,000 PLS deposit reverts with `DebtBelowMinimum()`
(`0xcbcb2256`) and the UI says so first.

**The poke button is a first-class control, not a utility.** Thaler ships with
no keeper by decision. If the oracle is stale, minting stops until somebody
pokes it, so the price age and the cooldown are on screen at all times.

## Addresses

Hardcoded in `index.html` under `const A`. PulseChain mainnet, chain 369.

| | |
|---|---|
| Thaler (THLR) | `0x42120CaeAeB97FF51A43d9d94f907b2305D18985` |
| ThalerOracle | `0x2d90F379CF56897E8CA2E4e67A4F5c872F03610a` |
| ThalerVault | `0xdb6F36dA27483D9DC572c7B4904456b482ae200f` |
| ThalerSortedVaults | `0x7bD7b6866A238eA8F9A2Ad712320baeEC4c8c8e7` |
| ThalerLens | `0xF4fa1E2394Ad6bd3a1669067001839b096235355` |

All five are verified `exact_match` on Sourcify.

## Not done yet

- **ethers is loaded from a CDN.** For genuine IPFS self-containment it has to
  be inlined; a CDN script tag is a dependency on a server that can be blocked.
- **Mobile layout is measured, not phone-tested.** Rendering the page in an
  iframe gives it a real viewport, so media queries evaluate properly and
  overflow can be measured rather than guessed. At 320, 360, 390, 414 and
  768px there is now no horizontal scroll and nothing escapes the viewport
  except inside the deliberately scrollable tab strip. Inputs are 16px, which
  is what stops iOS zooming when a field is focused. This has still never been
  opened on an actual phone, and touch behaviour is untested.

  The measurement found a real defect: grid and flex children default to
  `min-width: auto`, so the cards refused to shrink below their content's
  min-content width and forced a hard 422px floor — horizontal scroll at every
  phone size. `.grid>*{min-width:0}` is the fix.
- **Liquidation has never been exercised on-chain, and cannot be staged.**
  Minting floors at 150% and liquidation triggers at 110%, so any position you
  are able to create is about 27% of price fall away from being liquidatable,
  and interest alone takes roughly 36 years to close that gap. It needs a real
  market move, not a test. The path is in the page and covered by the fork
  tests; what is missing is a live execution, and no amount of care supplies
  one.
- No surplus-claim button (`claimCollateralSurplus`). A vault closed out by a
  redemption or a full liquidation leaves its collateral there, and right now
  the only way to take it is a direct contract call.

## The audit, and what it found

Every calculation was tested against the contract's own predicate rather than
against itself. `test-maths.cjs` evaluates `ThalerVault._isSafeAt` directly:

```
mulDiv(col * 100, price, PRECISION) >= debt * 150
```

**It found that every collateral requirement was truncating, and every one of
them would have reverted.** "Withdraw the maximum" left the position at 149.99%
against a 150% floor; "deposit this much to get healthy" landed just short of
healthy. Five withdraw cases and four top-up cases, all rejected by the
contract. The rule now is: **requirements round up, allowances round down**,
and `ceilDiv` is used for every requirement.

`test-methods.cjs` resolves and simulates all eleven write methods against the
deployed contracts using the exact pattern the page uses,
`contract.getFunction(name).staticCall(...)`. It exists because the first
version verified writes with `cast` instead, and so missed that
`Function.prototype.bind` strips the properties ethers attaches to contract
methods -- which had broken every write path in the application.

Run `node app/test-maths.cjs`, `node app/test-methods.cjs` and `node app/test-handlers.cjs`
(the second needs `ethers`; it skips cleanly if absent, and the vendored
bundle is gitignored).

**`test-maths.cjs` extracts the real functions from `index.html` and evaluates
them**, rather than restating the formulas. An earlier version copied them,
which meant the page could regress while the test stayed green -- and it
allowed one unit of slack, so 149% passed as 150% and it hid the very defect
it was written to find. It also greps the shipped handlers for the specific
guards below, which is how the debt-free-close fix was caught having been
applied to the preview but not to the handler.

### Cancelling a timer does not cancel a request

Debouncing introduced a race the first harness could not see. `clearTimeout`
stops a pending timer; it does nothing to a request already in flight. Type,
wait for the quote to start, type again: two `redemptionPlan` calls are open,
and if the older one answers last it overwrites the newer. The box then sees
`asked !== typed`, falls back to "working out what this would draw", and sits
there — nothing is left to re-render it. `quoteRedeem` now carries a sequence
number and discards any reply that has been superseded.

The harness missed this because its first version of "real timers" ran every
`setTimeout` as a microtask and made `clearTimeout` a no-op. That tests
deferred execution and nothing else: not the 350ms interval, and not
cancellation — which is precisely where the bug was. It now queues timers with
their delays, fires them in scheduled order, and really removes a cancelled
one, so the debounce and the cancellation are both asserted. The planner mock
can also be held open, so two replies can be made to land in the wrong order on
purpose.

## The money formatter was dropping pennies

`fUSD` stripped trailing zeros, which is right for a nine-decimal price —
`$0.000005000` reads better as `$0.000005` — and wrong for money, where fifty
cents rendered as `$0.5` and looks like a bug. It now strips only at the
precisions used for prices and keeps both decimals for money. This was
pre-existing and affected every dollar figure on the page.

The first test written for it extracted the function with a regex that quoted
the implementation (`d>2`). Mutating the behaviour then failed the test with
"could not extract" rather than with a wrong number — red for the wrong
reason, and repairable by updating the regex, which would have blessed the
regression. The extraction now matches braces instead, and the same mutation
names the behaviour: `$0.5 (want $0.50)`.

## test-handlers.cjs, and why grepping was not enough

`test-maths.cjs` grepped the page for `repayAll ||` and passed. It matched the
**preview**, while `act()` still shipped `v >= S.debt` and submitted a short
repayment. The fix was reported as done and was not connected to the
transaction at all.

`test-handlers.cjs` runs the page's real script against a DOM built **from the
actual markup**, connects a mock wallet, clicks the controls, and asserts the
arguments that reach the contract:

```
Max writes a rounded figure short of the debt   box="5" debt=5.000000123456789
amount sent covers the whole debt               sent=5.005001123580245789
no sub-minimum remainder is left                (clears it)
a typed partial repayment is not inflated       sent=1
```

Disconnecting the flag again makes it fail with `sent=5`, `remainder=
0.000000123456789` — while `test-maths` and `test-methods` both stay green.
That is the measurement of what the other two cannot see.

Because the DOM comes from the markup, an id the script talks to but the page
never renders fails here too. `#pricewarn` was exactly that: referenced in
JavaScript, absent from the HTML, so the warning could never have appeared.

## Two prices, and which number decides what

A vault has **two ratios at once** and they are not interchangeable:

| ratio | measured at | what it governs |
|---|---|---|
| `collateralRatio()` | `peekPriceView()` | **nothing.** It is the figure the contract reports, and the page displays it, but no gate is decided by it |
| conservative | `_conservativePrice()` = `min(peekPriceView, pendingTarget)` | the **150%** floor, because that is what `mint` and `withdraw` actually enforce |
| liquidation | spot when `isSpot && p > 0`, else `peekPriceView()` | the **110%** threshold, and nothing else decides it |

The middle row is the correction a review had to make twice: borrowing and
withdrawal enforce `_conservativePrice()`, which takes a lower pending target
into account, so `collateralRatio()` can read 155% while the contract refuses
the mint at 148%.

**There is deliberately no second liquidation branch.** An earlier version
checked the liquidation ratio and then fell back to `collateralRatio()`, so a
vault at 105% on `peekPriceView` but 115% on an active spot price was declared
"Liquidatable now" while the contract's own liquidation view said it was safe
— which happens when spot rebounds before an oracle update clears a
previously armed warning. Liquidation eligibility now depends on exactly one
number.

The boundary is tested in both directions: `ThalerVault` liquidates on
`ratio < LIQUIDATION_RATIO`, so **exactly 110% is not liquidatable** and 109%
is.

The risk banner read the first number and so could announce *"PLS must fall
11.3% further before you are liquidated"* while the vault stood at 106% at the
liquidation price and a liquidator was already being paid to disagree. The
banner now computes the ratio at the liquidation price, names that price when
the two differ, and says `(spot)` when it is the spot branch.

The fallback mirrors the Lens exactly. `getLiquidationPrice()` returning a
figure with `isSpot = false` means *that figure is not usable*; the contract
falls back to `peekPriceView()`, and taking the returned number anyway used a
price the contract would never use.

## Four things a review caught after the first pass

**Repay-all is tracked, not inferred.** The Max button writes a 6-decimal
rounding of the debt into the box, which is strictly *less* than the debt
whenever it has a seventh decimal. Inferring "all of it" from `v >= debt` was
therefore false exactly when it mattered, submitting a short payment that left
a sub-minimum remainder and reverted. A flag now records the intent, and
typing in the box clears it.

**The price matches `_conservativePrice`.** Borrowing and withdrawal use
`min(_safeMintPrice(), pendingTarget)`. `_safeMintPrice()` advances the oracle,
so its read-only mirror is `peekPriceView()`, not `lastPrice()` — `committed`
is only the same number while nothing is pending and no fallback is in play.
The page reads `peekPriceView()`, takes the lower of it and any pending target,
and says on screen when that differs from the headline price. Liquidation reads
its own branch through `getLiquidationPrice()`, which may be spot, because the
ratio that decides whether you are liquidatable is measured there and not at
the mint price.

**Max withdraw keeps a margin.** Ceiling rounding makes the snapshot exact; it
does not keep it valid until the transaction mines. Debt accrues continuously,
so a withdrawal computed to land on exactly 150% is already under it by the
next block. `MARGIN_BPS` is 20 — 0.20% of the debt, which at 1% a year is about **73
days** of accrual, not the 18 hours an earlier version of this file claimed.
That is deliberately far more than any transaction needs: the cost of the
margin is a sliver of collateral left behind, and the cost of being short is a
revert. The test asserts the contract's predicate still holds after 12
seconds, an hour and twelve hours.

**Close works on a debt-free vault.** `closeVault()` reverts only when
collateral *and* debt are both zero, so a position with collateral and no debt
closes fine. Demanding debt trapped exactly the position the Repay tab tells
people to create.

## The redeemer and the liquidator

The page used to cover only the borrower. Deposit, mint, repay, withdraw,
close and the Stability Pool were all there; redemption and liquidation were
not, and the only trace of them was two error names in the ABI. That is a
strange gap, because redemption is the peg's floor: whenever THLR trades
below a dollar, buying it and redeeming it for a dollar of PLS is profitable,
and that is the whole mechanism by which the price comes back. A floor that
requires hand-crafting a contract call is not a floor anybody will use.

Neither job needs a vault, so both cards read their target from the sorted
list rather than from your own position, and both planners come from the Lens
(`redemptionPlan`, `isLiquidatable`, `riskiestVaults`) rather than being
re-derived here. `redemptionPlan` returns the re-insert hints the contract
wants for the one vault a walk may partially redeem; passing zeros instead
works only while the list is short.

### The redemption cap is not monotonic, so it cannot be cached

This is the part that nearly shipped wrong. The obvious design is to read the
maximum redeemable once per refresh and clamp whatever is typed against it.
It gives the wrong answer, because asking for a vault's **whole** debt closes
it and draws all of it, while asking for a wei less is a partial and gets
trimmed back to leave `MIN_DEBT`. Measured against the live deployment:

```
ask 6.000053957  ->  6.000053957 drawn, the vault closes
ask 6.000000000  ->  1.000053957 drawn, trimmed to the minimum
ask 3.000000000  ->  1.000053957 drawn, trimmed to the minimum
```

Asking for less can get you less than asking for everything, so no single
number describes the cap. A clamping preview would have promised 3.00 THLR
where the chain pays 1.000054. Every quote therefore comes from the planner
itself, debounced by 350ms, and the box says "working out what this would
draw" until the answer lands rather than showing a figure it cannot stand
behind. The amount that reaches `redeem()` is the planner's, never the typed
one, so the allowance, the fee quote and the executed redemption all describe
the same transaction.

`maxFeeBps` is passed as the quoted fee exactly. The fee rises with the size
of a redemption relative to supply, so if somebody redeems ahead of you the
call reverts rather than quietly charging more; it decays over time, and a
lower fee passes the check fine.

### A fourth price, and redemption uses it

The page already tracked three prices. Redemption needs a fourth distinction,
and the first version got it wrong. `redeem()` prices at `_safeMintPrice()`.
`_conservativePrice()` — which is `_safeMintPrice()` floored by any pending
target — governs borrowing and withdrawal, **not** redemption. The preview was
quoting at the conservative one, and because the payout is `drawn = got / price`,
a smaller divisor buys more: with a target 20% below the committed price the box
overstated the PLS by **25%**, showing 249,019 where the chain pays 199,215.

The bug was latent rather than visible, because `pendingTarget` is zero most of
the time and the two numbers then agree. It would have appeared exactly when the
oracle was stepping down — which is when somebody is most likely to be redeeming.
`ThalerLens.redemptionPlan` uses `_priceView()` for the same reason, so the page
now stores `S.mintPrice` alongside `S.price` and keeps them apart.

### The amount you enter is a limit, not a promise

The first version sent the planner's quoted fill, reasoning that the allowance,
the fee quote and the amount should all describe one transaction. That is wrong,
and the way it fails is quiet.

Authorise 10 THLR against a vault holding 6 of debt. The planner says 6 — the
whole debt, so the vault closes. The page sends exactly 6. Interest then accrues
before the block lands and the debt becomes 6.0000001. Now 6 is a **partial**,
and the `MIN_DEBT` rule trims a partial back to leave 5, so the fill collapses
from 6 THLR to about 1. The fee ceiling does not catch this; nothing does.

`redeem()` burns `thlrAmount - remaining`, so a larger figure is a **limit**, not
an overpayment. The page now sends what the user authorised and uses the planner
only for the preview and the hints — and the hints are safe to send stale, because
the sorted list treats a hint as *"an optimisation, never a trusted input"* and
discards one that no longer refers to a member.

### Liquidation refuses what the contract would refuse

`liquidate()` reverts with `SelfLiquidation` if you aim it at your own vault,
so the buttons go dead when the riskiest vault is yours and the card says to
repay it instead. "Use the pool" spends depositors' THLR and costs you only
gas, which is why a vault under 110% rarely stays there; "use my THLR" burns
your own and pays you the discount. Both pass the full debt, so the vault
closes and the list entry is removed, which is why their hints go unused.

## Max buttons

Each one means something different and each is derived, not guessed:

| button | value | why |
|---|---|---|
| wallet max | native balance minus 20,000 PLS | a max deposit must still afford its own gas |
| max safe withdraw | `col - ceil(debt * 150 / price)` | the most that still clears the floor |
| all of it (repay) | the debt, sent with a buffer | `repay` caps at the real debt, so overshooting is safe and absorbs interest |
| balance / deposited | THLR held / THLR in the pool | the Stability Pool field serves both buttons, so it needs both |

## The minimum borrow is computed, never printed

`MIN_DEBT` is 5 THLR, but that constant is not the number to put on screen.
`ThalerVault` stores debt as shares and `_sharesForDebt` floors, so the debt
that ends up existing is

```
floor(floor(amount * 1e18 / debtIndex) * debtIndex / 1e18)
```

which equals `amount` only when the first floor is exact. A mint of exactly
`MIN_DEBT` therefore succeeds **if and only if `debtIndex` divides
`MIN_DEBT * 1e18` = 5e36 evenly** — true at index 1.0, and at exact fractions
such as 1.25 and 2.0, false for essentially every index that real interest
produces. Sampling 200,000 random indices in [1.0, 1.1) found none that
divided it.

So it is not that every index above 1.0 fails; it is that almost all of them
do. Confirmed against the deployed contract at index `1.000002368721461187`:
`mint(5e18)` reverts `DebtBelowMinimum`, `mint(5e18 + 1)` succeeds.

The page reads `debtIndex()` and computes the floor. Because the true minimum
is 5 THLR plus a wei — nineteen significant figures, unusable — the suggestion
rounds up to six decimals and comes with a link that fills it in.
