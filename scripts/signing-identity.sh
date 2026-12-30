#!/bin/bash
#
# Print the SHA-1 of the "Developer ID Application" identity to sign with: of the
# valid ones in the keychain, the one that expires last.
#
#   scripts/signing-identity.sh [keychain]      (default: login.keychain-db)
#
# Prints a hash and not the name, because a renewed certificate has the same name
# as the one it replaces. While both are in the keychain, codesign refuses that
# name as ambiguous (#270).
#
# Reads the keychain, never writes to it. Exit 1: no valid identity.
#
# Test: scripts/test-signing-identity.sh

set -euo pipefail

KEYCHAIN="${1:-login.keychain-db}"

# Identities, not certificates: only these have their private key here.
VALID=$(security find-identity -v -p codesigning "$KEYCHAIN" \
    | awk '/"Developer ID Application/ {print $2}')
[ -n "$VALID" ] || exit 1

CERTIFICATES=$(security find-certificate -a -c "Developer ID Application" -Z -p "$KEYCHAIN")

BEST=""
BEST_END=0
for HASH in $VALID; do
    END=$(awk -v want="$HASH" '
            /^SHA-1 hash:/ {mine = ($3 == want)}
            mine && /^-----BEGIN/, /^-----END/ {if (mine) print}
        ' <<<"$CERTIFICATES" | openssl x509 -noout -enddate)
    END=$(LC_ALL=C date -j -u -f "%b %d %T %Y GMT" "${END#notAfter=}" +%s)
    if [ "$END" -gt "$BEST_END" ]; then
        BEST="$HASH"
        BEST_END="$END"
    fi
done
echo "$BEST"
