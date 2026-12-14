#!/bin/sh
# tests/hash-cert-tests.sh - verifies hash-cert.sh against OpenSSL.
# Needs openssl on the host. Uses a generated CA (PEM and DER) and checks:
#   - the printed <subject_hash_old>.0 matches openssl
#   - --pem-out produces a PEM that decodes back to the exact same DER
#   - a PEM bundle resolves to its first certificate
set -u

REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d /tmp/mitm-hashcert-tests.XXXXXX) || exit 1
trap 'rm -rf "$T"' EXIT INT TERM
FAILED=0
PASSES=0
pass() { PASSES=$((PASSES + 1)); printf '  ok   %s\n' "$*"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$*"; }

command -v openssl >/dev/null 2>&1 || { echo "openssl not found" >&2; exit 2; }

openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/key.pem" -out "$T/ca.pem" \
    -days 2 -subj '/CN=hash-cert test CA/O=Test Org' >/dev/null 2>&1 || exit 1
openssl x509 -in "$T/ca.pem" -outform DER -out "$T/ca.der" 2>/dev/null || exit 1
EXPECT=$(openssl x509 -in "$T/ca.pem" -noout -subject_hash_old)

GOT=$(sh "$REPO/hash-cert.sh" "$T/ca.pem")
[ "$GOT" = "$EXPECT.0" ] && pass "PEM hash matches openssl ($GOT)" || fail "PEM hash $GOT != $EXPECT.0"

GOT=$(sh "$REPO/hash-cert.sh" "$T/ca.der")
[ "$GOT" = "$EXPECT.0" ] && pass "DER hash matches openssl" || fail "DER hash $GOT != $EXPECT.0"

if sh "$REPO/hash-cert.sh" --pem-out "$T/out.pem" "$T/ca.pem" >/dev/null 2>&1; then
    pass "pem-out succeeded"
else
    fail "pem-out failed"
fi
if [ -s "$T/out.pem" ] && openssl x509 -in "$T/out.pem" -noout 2>/dev/null; then
    pass "pem-out parses as X.509"
else
    fail "pem-out is not a parseable certificate"
fi
openssl x509 -in "$T/out.pem" -outform DER -out "$T/out.der" 2>/dev/null
cmp -s "$T/ca.der" "$T/out.der" && pass "pem-out round-trips to identical DER" || fail "pem-out DER differs"
[ "$(wc -l < "$T/out.pem" | tr -d ' ')" -gt 10 ] && pass "pem-out is not header-only ($(wc -c < "$T/out.pem" | tr -d ' ') bytes)" \
    || fail "pem-out is header-only"

openssl x509 -in "$T/ca.pem" -out "$T/openssl.pem" 2>/dev/null
cmp -s "$T/openssl.pem" "$T/out.pem" && pass "pem-out is byte-identical to openssl's PEM (64-column lines)" \
    || fail "pem-out differs from openssl's PEM encoding"

cat "$T/ca.pem" "$T/ca.pem" > "$T/bundle.pem"
GOT=$(sh "$REPO/hash-cert.sh" --pem-out "$T/bundle-out.pem" "$T/bundle.pem")
[ "$GOT" = "$EXPECT.0" ] && pass "bundle uses the first certificate" || fail "bundle hash $GOT != $EXPECT.0"
openssl x509 -in "$T/bundle-out.pem" -outform DER -out "$T/bundle.der" 2>/dev/null
cmp -s "$T/ca.der" "$T/bundle.der" && pass "bundle pem-out holds only the first certificate" || fail "bundle pem-out is wrong"

# A PEM with a single unwrapped base64 line must still stage correctly.
{
    printf '%s\n' '-----BEGIN CERTIFICATE-----'
    awk '/-----BEGIN CERTIFICATE-----/{f=1;next}/-----END CERTIFICATE-----/{f=0}f' "$T/ca.pem" | tr -d '\n'
    printf '\n%s\n' '-----END CERTIFICATE-----'
} > "$T/unwrapped.pem"
GOT=$(sh "$REPO/hash-cert.sh" --pem-out "$T/unwrapped-out.pem" "$T/unwrapped.pem")
[ "$GOT" = "$EXPECT.0" ] && pass "unwrapped PEM accepted" || fail "unwrapped PEM rejected"

if [ "$FAILED" -eq 0 ]; then
    echo "PASS: $PASSES checks passed, 0 failed"
    exit 0
fi
echo "FAIL: $FAILED check(s) failed, $PASSES passed"
exit 1
