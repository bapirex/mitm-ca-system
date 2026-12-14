#!/bin/sh
# tests/action-tests.sh - on-device staging paths, run on the host:
#   - action.sh stages PEM/DER/.0 files under their computed hash name
#   - a misnamed or corrupt .0 can never be staged as-is
#   - re-running is idempotent; a same-hash different CA is refused
#   - hash-cert.sh works when TMPDIR points nowhere useful
#   - customize.sh carries Action-staged CAs over a module update
# Needs openssl on the host.
set -u
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d /tmp/mitm-action-tests.XXXXXX) || exit 1
trap 'rm -rf "$T"' EXIT INT TERM
FAILED=0
PASSES=0
pass() { PASSES=$((PASSES + 1)); printf '  ok   %s\n' "$*"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$*"; }
command -v openssl >/dev/null 2>&1 || { echo "openssl not found" >&2; exit 2; }

mkca() {  # $1 = file stem, $2 = CN
    openssl req -x509 -newkey rsa:2048 -nodes -keyout "$T/$1.key" -out "$T/$1.pem" \
        -days 2 -subj "/CN=$2" >/dev/null 2>&1 || exit 1
}
mkca a "action test A"
mkca b "action test B"
mkca c "action test C"
HA=$(openssl x509 -in "$T/a.pem" -noout -subject_hash_old).0
HB=$(openssl x509 -in "$T/b.pem" -noout -subject_hash_old).0
HC=$(openssl x509 -in "$T/c.pem" -noout -subject_hash_old).0

MOD=$T/module
mkdir -p "$MOD/certs" "$T/sdcard"
cp "$REPO/action.sh" "$REPO/hash-cert.sh" "$MOD/"
cp "$T/a.pem" "$T/sdcard/a.pem"
openssl x509 -in "$T/b.pem" -outform DER -out "$T/sdcard/b.der" 2>/dev/null
cp "$T/c.pem" "$T/sdcard/deadbeef.0"          # pre-hashed, wrong name
printf 'not a certificate\n' > "$T/sdcard/junk.0"

OUT=$(MITM_SRC=$T/sdcard sh "$MOD/action.sh" 2>&1)
for h in "$HA" "$HB" "$HC"; do
    [ -f "$MOD/certs/$h" ] && pass "staged as computed name $h" || fail "$h not staged"
done
[ -e "$MOD/certs/deadbeef.0" ] && fail "misnamed .0 staged under its wrong name" || pass "misnamed .0 renamed to its real hash"
[ -e "$MOD/certs/junk.0" ] && fail "corrupt .0 staged" || pass "corrupt .0 refused"
printf '%s\n' "$OUT" | grep -q 'done: 3 staged, 0 already present, 1 failed' \
    && pass "summary counts correct" || fail "summary wrong: $(printf '%s' "$OUT" | tail -n 2 | tr '\n' ' ')"
openssl x509 -in "$MOD/certs/$HB" -noout 2>/dev/null && pass "DER input staged as parseable PEM" || fail "DER staging broken"
ls -A "$MOD/certs" | grep -q '^\.staging-' && fail "temp files left in certs/" || pass "no temp files left"

OUT=$(MITM_SRC=$T/sdcard sh "$MOD/action.sh" 2>&1)
printf '%s\n' "$OUT" | grep -q 'done: 0 staged, 3 already present, 1 failed' \
    && pass "re-run is idempotent" || fail "re-run not idempotent: $(printf '%s' "$OUT" | tail -n 1)"

# A host-staged copy (tools/add-cert.sh writes openssl PEM) counts as present.
rm -f "$MOD/certs/$HA"
openssl x509 -in "$T/a.pem" -out "$MOD/certs/$HA" 2>/dev/null
OUT=$(MITM_SRC=$T/sdcard sh "$MOD/action.sh" 2>&1)
printf '%s\n' "$OUT" | grep -q '3 already present' && pass "openssl-staged PEM recognised as identical" || fail "openssl PEM treated as different"

# A v1.1.0-staged copy (base64's 76-column lines re-split into 64 + 12)
# is the same CA in a different encoding.
openssl x509 -in "$T/a.pem" -outform DER 2>/dev/null | base64 -w 76 \
    | awk '{ for (i = 1; i <= length($0); i += 64) print substr($0, i, 64) }' > "$T/body"
{ echo '-----BEGIN CERTIFICATE-----'; cat "$T/body"; echo '-----END CERTIFICATE-----'; } > "$MOD/certs/$HA"
cmp -s "$MOD/certs/$HA" "$T/a.pem" && fail "fixture is not a v1.1.0-style encoding" || pass "v1.1.0-style encoding fixture built"
OUT=$(MITM_SRC=$T/sdcard sh "$MOD/action.sh" 2>&1)
printf '%s\n' "$OUT" | grep -q '3 already present' && pass "v1.1.0-encoded copy recognised as the same CA" || fail "v1.1.0 copy reported as different: $(printf '%s' "$OUT" | tail -n 1)"
ls -A "$MOD/certs" | grep -q '^\.current-\|^\.staging-' && fail "temp files left after comparison" || pass "comparison leaves no temp files"

# Same file name, different CA: never overwrite.
printf 'other\n' > "$MOD/certs/$HA"
OUT=$(MITM_SRC=$T/sdcard sh "$MOD/action.sh" 2>&1)
[ "$(cat "$MOD/certs/$HA")" = "other" ] && pass "existing different CA not overwritten" || fail "existing CA overwritten"
printf '%s\n' "$OUT" | grep -q 'different CA with the same hash' && pass "hash clash reported" || fail "hash clash not reported"

GOT=$(TMPDIR=$T/does-not-exist sh "$REPO/hash-cert.sh" "$T/a.pem" 2>/dev/null)
[ "$GOT" = "$HA" ] && pass "hash-cert falls back when TMPDIR is unusable" || fail "hash-cert TMPDIR fallback ($GOT)"
before=$(ls -A /tmp | grep -c '^hashcert\.' || true)
sh "$REPO/hash-cert.sh" "$T/a.pem" >/dev/null 2>&1
after=$(ls -A /tmp | grep -c '^hashcert\.' || true)
[ "$after" -le "$before" ] && pass "hash-cert removes its temp dir" || fail "hash-cert leaked a temp dir"

# Action under umask 0 (as KernelSU runs it) must not create writable files.
rm -rf "$MOD/certs"
( umask 000; MITM_SRC=$T/sdcard sh "$MOD/action.sh" >/dev/null 2>&1 )
[ "$(stat -c %a "$MOD/certs")" = 755 ] && pass "certs/ created 755 under umask 0" || fail "certs/ is $(stat -c %a "$MOD/certs") under umask 0"
[ "$(find "$MOD/certs" -perm -o+w | wc -l | tr -d ' ')" = 0 ] && pass "no world-writable staged CA" || fail "world-writable staged CA"

# customize.sh: an update must keep CAs staged through Action.
OLD=$T/old-install/certs
NEW=$T/modules_update
mkdir -p "$OLD" "$NEW/certs"
cp "$REPO/customize.sh" "$NEW/"
printf 'device-staged\n' > "$OLD/11111111.0"
printf 'old copy\n' > "$OLD/22222222.0"
printf 'zip copy\n' > "$NEW/certs/22222222.0"
OUT=$( (ui_print() { echo "$*"; }; set_perm() { :; }; set_perm_recursive() { :; }
        MODPATH=$NEW MITM_OLD_CERTS=$OLD; . "$NEW/customize.sh") 2>&1)
[ -f "$NEW/certs/11111111.0" ] && pass "update keeps a device-staged CA" || fail "device-staged CA lost on update"
[ "$(cat "$NEW/certs/22222222.0")" = "zip copy" ] && pass "zip's own copy wins over the old one" || fail "old copy overwrote the zip's"
printf '%s\n' "$OUT" | grep -q 'kept 1 CA' && pass "carry-over reported" || fail "carry-over not reported"

if [ "$FAILED" -eq 0 ]; then
    echo "PASS: $PASSES checks passed, 0 failed"
    exit 0
fi
echo "FAIL: $FAILED check(s) failed, $PASSES passed"
exit 1
