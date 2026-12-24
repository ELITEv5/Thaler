# IPFS

The site is pinned to Pinata as one directory, so the dapp's `../` link
back to the landing page resolves inside the same CID.

| | |
|---|---|
| CID | `bafybeictzhxlfikjp5cf3har64hkm7p5h7tdchwpe5ozqofofvt7blejbi` |
| Pinned | 2026-12-24 |
| Supersedes | `bafybeidvxrl…taau` (Connect-passes-an-event fix), and `bafybeidakr…erea` before it |
| Name | `thaler-site` |
| Contents | 24 files, 1.10 MB — landing at `/`, dapp at `/app/` |

Re-pin with `./pin-site.sh` (`--dry-run` lists the payload first). It
reads the JWT from `~/.config/pinata/jwt` and never puts it in argv.

## Verified at pin time

Every one of the 24 files was pulled back off IPFS and compared byte for
byte against `_site/`: all identical. Served locally, those pulled-back
bytes read PulseChain, load ethers and the font, parse the manifest, and
raise zero CSP violations. The only hosts the page contacts are the three
PulseChain RPCs — no Google, no CDN.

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

This CID is already in that worker's `ALLOW` list. The worker still needs
deploying from the `ogbnk@proton.me` Cloudflare account.

A Thaler-branded route (`ipfs.thaler.cash` pointing at the same worker
code) would be better than borrowing the SunSystem hostname, and is worth
doing before this is linked anywhere public.
