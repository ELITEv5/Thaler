#!/usr/bin/env bash
# Build and publish thaler.cash to Cloudflare Pages.
#
# WRANGLER FLIPS ACCOUNTS. `wrangler login` reuses whatever Cloudflare
# session the browser already has, which on this machine is the iCloud
# account. Open the login URL in a PRIVATE window and sign in as the
# proton account, or this deploys Thaler to the wrong place. The guard
# below refuses rather than letting that happen quietly.
set -euo pipefail
cd "$(dirname "$0")"

EXPECT="${THALER_CF_ACCOUNT:-ogbnk@proton.me}"
# whoami prints "...associated with the email foo@bar.com." -- the trailing
# full stop belongs to the sentence, and a greedy match swallows it, so the
# guard would have rejected the CORRECT account too.
WHO="$(wrangler whoami 2>/dev/null | grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+' | head -1 | sed 's/[.]*$//' || true)"
if [ "$WHO" != "$EXPECT" ]; then
  echo "REFUSING: wrangler is '$WHO', expected '$EXPECT'." >&2
  echo "  wrangler logout && wrangler login     # then use a PRIVATE window" >&2
  exit 1
fi

./build-site.sh
echo
echo "Deploying as $WHO ..."
wrangler pages deploy _site --project-name thaler --commit-dirty=true
