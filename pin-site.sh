#!/bin/zsh
# pin-site.sh [--dry-run]
#
# Pins ./_site to Pinata as a single directory, so the dapp's "../" link
# back to the landing page resolves inside the same CID.
#
# Reads the JWT from ~/.config/pinata/jwt (mode 600). Never pass it as an
# argument: anything in argv is visible to every process on the machine.
set -e
cd "$(dirname "$0")"
JWT_FILE=$HOME/.config/pinata/jwt
NAME=thaler-site
DRY=0
[[ $1 == --dry-run ]] && DRY=1

./build-site.sh >/dev/null
cd _site
# .DS_Store is Finder metadata: it bloats the DAG and leaks folder layout.
FILES=(${(f)"$(find . -type f ! -name '.DS_Store' | sed 's|^\./||' | sort)"})
TOTAL=0; for f in $FILES; do TOTAL=$(( TOTAL + $(stat -f%z "$f") )); done
echo "files:  ${#FILES} ($(echo "scale=2; $TOTAL/1048576" | bc) MB)"
if (( DRY )); then print -l -- $FILES | sed 's/^/          /'; echo "\n(dry run — nothing uploaded)"; exit 0; fi

[[ -r $JWT_FILE ]] || { echo "error: no JWT at $JWT_FILE"; exit 1 }
PERM=$(stat -f%A $JWT_FILE)
[[ $PERM == 600 ]] || { echo "error: $JWT_FILE is mode $PERM, expected 600"; exit 1 }

ARGS=(); for f in $FILES; do ARGS+=(-F "file=@$f;filename=$NAME/$f"); done
echo "uploading..."
RESP=$(curl -sS --fail-with-body -X POST \
  -H "Authorization: Bearer $(<$JWT_FILE)" \
  "${ARGS[@]}" -F "network=public" -F "name=$NAME" \
  https://uploads.pinata.cloud/v3/files) || {
    echo "  v3 said: $(echo "$RESP" | head -c 300)"
    echo "  trying the legacy pinning endpoint..."
    RESP=$(curl -sS --fail-with-body -X POST \
      -H "Authorization: Bearer $(<$JWT_FILE)" \
      "${ARGS[@]}" \
      -F 'pinataOptions={"cidVersion":1}' \
      -F "pinataMetadata={\"name\":\"$NAME\"}" \
      https://api.pinata.cloud/pinning/pinFileToIPFS) || {
        echo "upload failed:"; echo "$RESP" | head -5; exit 1
      }
  }
CID=$(echo "$RESP" | sed -n 's/.*"cid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
[[ -n $CID ]] || CID=$(echo "$RESP" | sed -n 's/.*"IpfsHash"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
[[ -n $CID ]] || { echo "no CID in response:"; echo "$RESP" | head -5; exit 1 }
echo "\nCID: $CID"
echo "  landing  https://gateway.pinata.cloud/ipfs/$CID/"
echo "  dapp     https://gateway.pinata.cloud/ipfs/$CID/app/"
