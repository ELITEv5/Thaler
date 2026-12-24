#!/usr/bin/env bash
# Stages exactly what goes on the web into ./_site, and nothing else.
# An allow-list, not an ignore-list: a new test file or note added to app/
# must be named here before it can ever reach the public site.
set -euo pipefail
cd "$(dirname "$0")"
rm -rf _site && mkdir -p _site/app

cp index.html            _site/
cp -R fonts             _site/fonts
# Only the two brand files the pages actually reference. The .uri,
# .contracturi.txt and roundtrip artefacts are internal and were shipping.
mkdir -p _site/brand/render
cp brand/thaler-compact.svg              _site/brand/
cp brand/render/thaler-compact.svg.png   _site/brand/render/
cp brand/render/og-card.png              _site/brand/render/
cp manifest.webmanifest  _site/
cp -R icons             _site/icons
cp app/index.html        _site/app/
cp app/manifest.webmanifest _site/app/
cp -R app/icons         _site/app/icons
cp app/ethers.umd.min.js _site/app/
cp -R app/fonts         _site/app/fonts
cp _headers              _site/ 2>/dev/null || true

# ── the IPFS link ────────────────────────────────────────────────────────
# The CID lives in IPFS.md and is injected here, so no hash is ever
# hand-typed into the HTML. Note the inherent lag: a page cannot contain
# the CID of the pin that contains it, so this points at the PREVIOUS
# pinned release -- which is the honest thing for it to point at anyway,
# since that release is the one already published and verifiable.
CID=$(grep -oE 'bafybei[a-z2-7]{52}' IPFS.md | head -1)
if [ -z "$CID" ]; then echo "REFUSING: no CID found in IPFS.md" >&2; exit 1; fi
GW="https://sunsystem-gateway.sun-systems.workers.dev/ipfs/$CID"
for f in _site/index.html _site/app/index.html; do
  /usr/bin/sed -i '' "s|__IPFS_URL__|$GW|g; s|__IPFS_CID__|$CID|g" "$f"
done

# Refuse to ship anything that is not meant to be public.
if find _site -name '*.cjs' -o -name 'REVIEW*' -o -name '*.sol' -o -name '.env*' | grep -q .; then
  echo "REFUSING: non-public files staged:" >&2
  find _site -name '*.cjs' -o -name 'REVIEW*' -o -name '*.sol' -o -name '.env*' >&2
  exit 1
fi
echo "staged $(find _site -type f | wc -l | tr -d ' ') files, $(du -sh _site | cut -f1)"
find _site -type f | sed 's|^_site|  |' | sort
