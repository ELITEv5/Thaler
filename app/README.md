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
- **Mobile layout is unverified.** The grid collapses below 900px and the tab
  strip scrolls horizontally, but it has not been looked at on a real phone.
- No vault has ever been opened against the deployed contracts. Every figure
  above was checked by simulation, which is not the same as having done it.
- No liquidation or redemption interface. Both are permissionless and the Lens
  exposes `riskiestVaults` and `redemptionPlan` for them.
- No surplus-claim button (`claimCollateralSurplus`).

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

Run both with `node app/test-maths.cjs` and `node app/test-methods.cjs`
(the latter needs `ethers` beside it).

## Max buttons

Each one means something different and each is derived, not guessed:

| button | value | why |
|---|---|---|
| wallet max | native balance minus 20,000 PLS | a max deposit must still afford its own gas |
| max safe withdraw | `col - ceil(debt * 150 / price)` | the most that still clears the floor |
| all of it (repay) | the debt, sent with a buffer | `repay` caps at the real debt, so overshooting is safe and absorbs interest |
| balance / deposited | THLR held / THLR in the pool | the Stability Pool field serves both buttons, so it needs both |
