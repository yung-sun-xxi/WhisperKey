#!/bin/bash
#
# Test scripts/set-signing-secret.sh with throwaway certificates, and with `curl`
# and `gh` replaced by stubs. Sets no secret, touches no keychain and no network.
# Needs OpenSSL 3, as the script does. CI does not run it.
#
# Exit 0: every line says ok.

set -uo pipefail
cd "$(dirname "$0")" || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/signing-secret-test.XXXXXX") || exit 1
trap 'rm -rf "${TMP:?}"' EXIT
export STUB_DIR="$TMP"
NAME="Developer ID Application: TEST (TEAM123456)"
BAD=0

mkdir "$TMP/bin"
cat >"$TMP/bin/curl" <<'STUB'
#!/bin/bash
while [ "$1" != -o ]; do shift; done
openssl x509 -in "$STUB_DIR/g2.pem" -outform DER -out "$2"
STUB
cat >"$TMP/bin/gh" <<'STUB'
#!/bin/bash
cat >"$STUB_DIR/secret.$3"
STUB
chmod +x "$TMP/bin/curl" "$TMP/bin/gh"

authority() { # <file>
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$TMP/$1.key" -out "$TMP/$1.pem" -days 900 \
        -subj "/CN=Test Certification Authority/OU=$1" 2>/dev/null
}
# Carries the critical extension Apple puts into a Developer ID certificate.
leaf() { # <file> <authority> <common name>
    openssl req -newkey rsa:2048 -nodes -keyout "$TMP/$1.key" -subj "/CN=$3" 2>/dev/null \
        | openssl x509 -req -CA "$TMP/$2.pem" -CAkey "$TMP/$2.key" -days 365 -out "$TMP/$1.pem" \
            -extfile <(echo "1.2.840.113635.100.6.1.13=critical,DER:0500") 2>/dev/null
}
authority g2
authority g1
leaf new g2 "$NAME"
leaf old g1 "$NAME"
leaf other g2 "Apple Development: TEST (AAAAAAAAAA)"
bundle() { openssl pkcs12 -export -legacy -passout pass:typed -out "$TMP/$1.p12" "${@:2}"; }
bundle new -inkey "$TMP/new.key" -in "$TMP/new.pem"
bundle old -inkey "$TMP/old.key" -in "$TMP/old.pem"
bundle other -inkey "$TMP/other.key" -in "$TMP/other.pem"
bundle both -inkey "$TMP/new.key" -in "$TMP/new.pem" -certfile "$TMP/old.pem"
bundle nokey -nokeys -in "$TMP/new.pem"

run() { # <p12> <password>
    rm -f "$TMP"/secret.*
    OUT=$(printf '%s\n' "$2" | PATH="$TMP/bin:$PATH" ./set-signing-secret.sh "$TMP/$1.p12" 2>&1)
}
refuses() { # <what> <p12> <password> <words of the error>
    if run "$2" "$3"; then echo "BAD  $1: accepted"; BAD=1
    elif [[ "$OUT" != *"$4"* ]]; then echo "BAD  $1: $OUT"; BAD=1
    elif ls "$TMP"/secret.* >/dev/null 2>&1; then echo "BAD  $1: a secret was set"; BAD=1
    else echo "ok   $1 is refused"; fi
}
expect() { # <what> <command>...
    if "${@:2}"; then echo "ok   $1"; else echo "BAD  $1"; BAD=1; fi
}

refuses "a wrong password" new wrong "cannot open the file"
refuses "a certificate from the old intermediate" old typed "not issued by the G2 intermediate"
refuses "another kind of certificate" other typed "not a Developer ID Application"
refuses "two certificates in one file" both typed "holds 2 certificates"
refuses "a certificate without its key" nokey typed "no private key"

run new typed
expect "a G2 certificate is accepted" [ $? -eq 0 ]
base64 -d <"$TMP/secret.SIGNING_CERTIFICATE_P12_BASE64" >"$TMP/result.p12"
RESULT=$(openssl pkcs12 -legacy -in "$TMP/result.p12" -nodes \
    -passin "pass:$(cat "$TMP/secret.SIGNING_CERTIFICATE_PASSWORD")" 2>/dev/null)
expect "the secret holds one key" [ "$(grep -c 'BEGIN PRIVATE KEY' <<<"$RESULT")" = 1 ]
expect "the secret holds two certificates" [ "$(grep -c 'BEGIN CERTIFICATE' <<<"$RESULT")" = 2 ]
expect "one of them is the intermediate" grep -q '^subject=.*OU=g2' <<<"$RESULT"
exit "$BAD"
