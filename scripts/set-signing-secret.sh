#!/bin/bash
#
# Put a renewed Developer ID certificate into the repository secrets the release
# workflow signs with, SIGNING_CERTIFICATE_P12_BASE64 and
# SIGNING_CERTIFICATE_PASSWORD. The owner runs this, never an agent: it reads the
# private key. When and why: RELEASING.md.
#
#   scripts/set-signing-secret.sh <exported.p12>
#
# <exported.p12> is the "Developer ID Application" certificate exported from
# Keychain Access. The script asks for the password it was exported with, and:
#
#   1. checks that the file holds one certificate with its key, issued by Apple's
#      G2 intermediate, and prints when it expires;
#   2. adds that intermediate, so the file carries its whole chain (the runner
#      also needs it in the System keychain: RELEASING.md);
#   3. sets both secrets, with a new random password.
#
# The key never reaches the disk unencrypted. Nothing is written to a keychain,
# and the exported file is left for the owner to delete.

set -euo pipefail

INTERMEDIATE_URL="https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer"

fail() { echo "ERROR: $*" >&2; exit 1; }

[ $# -eq 1 ] || fail "usage: scripts/set-signing-secret.sh <exported.p12>"
[ -f "$1" ] || fail "no such file: $1"
P12="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
cd "$(dirname "$0")/.."

# macOS's own LibreSSL has no -legacy, and `security import` on the runner cannot
# read the encryption OpenSSL 3 uses without it ("MAC verification failed").
[[ "$(openssl version)" == "OpenSSL 3"* ]] || fail "OpenSSL 3 is needed: brew install openssl"

umask 077
TMP=$(mktemp -d "${TMPDIR:-/tmp}/signing-secret.XXXXXX")
trap 'rm -rf "${TMP:?}"' EXIT

printf 'Password the file was exported with: '
IFS= read -rs OLD_PASSWORD
echo
export OLD_PASSWORD

openssl pkcs12 -legacy -in "$P12" -passin env:OLD_PASSWORD -nokeys -out "$TMP/certificate.pem" 2>/dev/null \
    || fail "cannot open the file: wrong password, or not a .p12"
COUNT=$(grep -c "BEGIN CERTIFICATE" "$TMP/certificate.pem" || true)
[ "$COUNT" = 1 ] || fail "the file holds $COUNT certificates, expected 1: export only the new one"

SUBJECT=$(openssl x509 -in "$TMP/certificate.pem" -noout -subject)
[[ "$SUBJECT" == *"Developer ID Application: "* ]] || fail "not a Developer ID Application certificate: $SUBJECT"

curl -fsS -m 30 -o "$TMP/intermediate.cer" "$INTERMEDIATE_URL"
openssl x509 -inform DER -in "$TMP/intermediate.cer" -out "$TMP/intermediate.pem"
# -ignore_critical: Apple marks a certificate as Developer ID with a critical
# extension of its own, which openssl does not know.
openssl verify -ignore_critical -partial_chain -trusted "$TMP/intermediate.pem" "$TMP/certificate.pem" >/dev/null 2>&1 \
    || fail "not issued by the G2 intermediate, or expired: $(openssl x509 -in "$TMP/certificate.pem" -noout -issuer -enddate | tr '\n' ' ')"

NEW_PASSWORD=$(openssl rand -hex 24)
export NEW_PASSWORD
# Fails when the key is missing or belongs to another certificate.
openssl pkcs12 -export -legacy \
    -inkey <(openssl pkcs12 -legacy -in "$P12" -passin env:OLD_PASSWORD -nocerts -nodes 2>/dev/null) \
    -in "$TMP/certificate.pem" -certfile "$TMP/intermediate.pem" \
    -name "Developer ID Application" -passout env:NEW_PASSWORD -out "$TMP/signing.p12" \
    || fail "the file has no private key for this certificate: export it from My Certificates"

echo "$SUBJECT"
openssl x509 -in "$TMP/certificate.pem" -noout -enddate -fingerprint -sha1

base64 <"$TMP/signing.p12" | gh secret set SIGNING_CERTIFICATE_P12_BASE64
printf %s "$NEW_PASSWORD" | gh secret set SIGNING_CERTIFICATE_PASSWORD
echo "Both secrets are set. Now delete $P12: it holds the private key."
