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
- No liquidation or redemption interface. Both are permissionless and the Lens
  exposes `riskiestVaults` and `redemptionPlan` for them.
- No surplus-claim button (`claimCollateralSurplus`).
