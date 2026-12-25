# IPFS

The site is pinned to Pinata as one directory, so the dapp's `../` link
back to the landing page resolves inside the same CID.

| | |
|---|---|
| CID | `bafybeiajewducyb6437fwu7d7w6by4d3vw2yslrwrffdanjmlp2yzmjjfq` |
| Pinned | 2026-12-25 |
| Supersedes | `bafybeigoto…drsm` (before the sideways-slip fix and the mobile polish), and four before it |
| Name | `thaler-site` |
| Contents | 25 files, 1.30 MB — landing at `/`, dapp at `/app/` |

Re-pin with `./pin-site.sh` (`--dry-run` lists the payload first). It
reads the JWT from `~/.config/pinata/jwt` and never puts it in argv.

## Verified at pin time

Every one of the 25 files was pulled back off IPFS — through the gateway
worker, which is the only route that works — and compared byte for byte
against `_site/`: 25 identical, 0 mismatched, 0 unreachable. Served
locally, those pulled-back bytes read PulseChain (price, supply, ceiling
and vault count all live), load ethers and Instrument Serif, and raise
zero CSP violations; the only console output was a browser extension
arguing with another extension over `window.ethereum`. The only hosts the
page contacts are the three PulseChain RPCs — no Google, no CDN.

The dapp's own footer in this pin points at `bafybeigoto…drsm`, the pin
before it. That is the deliberate lag described in `build-site.sh`: a page
cannot contain the CID of the pin that contains it, so it points at the
release that is already published and verifiable.

## Do not link a public gateway directly

- **Pinata's own gateway returns 401 / `ERR_ID:00024`** for this account,
  and so does every older CID on it including SunSystem's. That is an
  account-level problem, not something about this pin.
- **ipfs.io and dweb.link rate-limit (429)**, and `cloudflare-ipfs.com`
  is gone.
- **ipfs.filebase.io serves the bytes but sends
  `default-src 'self'`** with no `script-src` and no `connect-src`. The
  page draws and nothing works: inline scripts never run and every RPC
  call is blocked. A `curl 200` from filebase proves nothing.

## The route that works

`~/SunSystem-Gateway` fetches from an upstream gateway **server-side**,
where the upstream's CSP is irrelevant, and re-serves the bytes under its
own headers. No service worker, so it also works inside a wallet's in-app
browser, where service-worker gateways render blank.

This CID is in that worker's `ALLOW` list and the worker is **deployed**
(version `68f7ef8b`, 2026-12-25). The five superseded Thaler CIDs are kept
on purpose so links already in the wild keep resolving.

The worker now also SETS what it strips from upstream. It had always
dropped the upstream's `Content-Security-Policy` and `X-Frame-Options` —
that is the whole reason it exists — but nothing put ours back, so every
dapp it served could be framed by anyone. It now sends
`frame-ancestors 'none'`, `X-Frame-Options: DENY`, `nosniff` and
`no-referrer`. Only `frame-ancestors` is sent as CSP, deliberately: a
fuller policy would intersect with each page's own meta CSP and break
dapps that need inline scripts and their own RPC hosts. `nosniff` was
checked first against Thaler's and PrivX's scripts, which the upstream
labels `text/javascript` correctly.

A Thaler-branded route (`ipfs.thaler.cash` pointing at the same worker
code) would be better than borrowing the SunSystem hostname, and is worth
doing before this is linked anywhere public.
