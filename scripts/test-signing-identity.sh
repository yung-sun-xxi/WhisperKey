#!/bin/bash
#
# Test scripts/signing-identity.sh with `security` replaced by a stub that lists
# throwaway certificates. Touches no keychain. CI does not run it.
#
# Exit 0: every line says ok.

set -uo pipefail
cd "$(dirname "$0")" || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/signing-identity-test.XXXXXX") || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
NAME="Developer ID Application: TEST (TEAM123456)"
BAD=0

# certificate <file> <days>: a certificate with that lifetime; prints its SHA-1.
certificate() {
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -subj "/CN=$NAME" \
        -days "$2" -out "$TMP/$1" 2>/dev/null
    openssl x509 -in "$TMP/$1" -noout -fingerprint -sha1 | sed 's/.*=//; s/://g'
}
OLD=$(certificate old.pem 33)
NEW=$(certificate new.pem 365)
NOKEY=$(certificate nokey.pem 900)

cat >"$TMP/security" <<'STUB'
#!/bin/bash
cat "$(dirname "$0")/$1.txt"
STUB
chmod +x "$TMP/security"

for PAIR in "$OLD old" "$NEW new" "$NOKEY nokey"; do
    echo "SHA-256 hash: 00"
    echo "SHA-1 hash: ${PAIR% *}"
    cat "$TMP/${PAIR#* }.pem"
done >"$TMP/find-certificate.txt"

# expect <what> <wanted output> <identity hash>...
expect() {
    local what="$1" want="$2" got
    shift 2
    {
        echo '  1) 1111111111111111111111111111111111111111 "Apple Development: TEST (AAAAAAAAAA)"'
        for hash in "$@"; do echo "  2) $hash \"$NAME\""; done
    } >"$TMP/find-identity.txt"
    got=$(PATH="$TMP:$PATH" ./signing-identity.sh any.keychain) || got="exit $?"
    if [ "$got" = "$want" ]; then echo "ok   $what"; else echo "BAD  $what: got $got"; BAD=1; fi
}

expect "one identity" "$OLD" "$OLD"
expect "two of the same name, the old one listed first" "$NEW" "$OLD" "$NEW"
expect "two of the same name, the new one listed first" "$NEW" "$NEW" "$OLD"
expect "no Developer ID identity" "exit 1"
exit "$BAD"
