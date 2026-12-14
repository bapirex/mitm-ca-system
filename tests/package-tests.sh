#!/bin/sh
# tests/package-tests.sh - checks the flashable zip built by make-zip.sh.
# Needs zip + unzip. Runs on a throwaway copy of the repo so the working tree
# is never modified.
set -u
REPO=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
T=$(mktemp -d /tmp/mitm-package-tests.XXXXXX) || exit 1
trap 'rm -rf "$T"' EXIT INT TERM
FAILED=0
PASSES=0
pass() { PASSES=$((PASSES + 1)); printf '  ok   %s\n' "$*"; }
fail() { FAILED=$((FAILED + 1)); printf '  FAIL %s\n' "$*"; }

command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1 || {
    echo "zip/unzip not found" >&2
    exit 2
}

mkdir -p "$T/repo"
(cd "$REPO" && tar cf - --exclude=.git .) | (cd "$T/repo" && tar xf -) || exit 1
printf 'package-test-cert\n' > "$T/repo/certs/ffff0001.0"
VER=$(sed -n 's/^version=//p' "$T/repo/module.prop" | head -n 1)
sh "$T/repo/tools/make-zip.sh" >/dev/null 2>&1 || { echo "make-zip failed" >&2; exit 1; }
ZIP="$T/repo/mitm-ca-system-$VER.zip"
[ -f "$ZIP" ] && pass "zip built ($(basename "$ZIP"))" || fail "zip not built"
LIST=$(unzip -l "$ZIP" 2>/dev/null)

for f in module.prop common.sh post-fs-data.sh service.sh action.sh \
         customize.sh uninstall.sh hash-cert.sh README.md LICENSE; do
    printf '%s\n' "$LIST" | grep -q " $f\$" && pass "$f packaged" || fail "$f missing from zip"
done
printf '%s\n' "$LIST" | grep -q ' certs/ffff0001\.0$' && pass "staged CA packaged" || fail "staged CA missing from zip"
printf '%s\n' "$LIST" | grep -q ' certs/\.gitkeep$' && pass "certs/.gitkeep packaged" || fail "certs/.gitkeep missing"
printf '%s\n' "$LIST" | grep -q '\.git/' && fail ".git leaked into zip" || pass "no VCS files in zip"
printf '%s\n' "$LIST" | grep -q ' tests/' && fail "tests/ leaked into zip" || pass "tests/ not shipped"
printf '%s\n' "$LIST" | grep -q 'tools/add-cert\.sh$' && pass "tools packaged" || fail "tools missing"

# --release: built from the committed tree only, never with a CA inside.
if command -v git >/dev/null 2>&1; then
    G="git -C $T/repo -c user.name=test -c user.email=test@invalid -c commit.gpgsign=false"
    rm -f "$ZIP"
    $G init -q && $G add -A && $G commit -qm fixture || { echo "git fixture failed" >&2; exit 1; }
    if sh "$T/repo/tools/make-zip.sh" --release >/dev/null 2>&1; then
        pass "--release builds from a clean tree"
    else
        fail "--release failed on a clean tree"
    fi
    unzip -l "$ZIP" 2>/dev/null | grep -q 'certs/[^/]*\.0$' \
        && fail "--release shipped a locally staged CA" || pass "--release ignores locally staged (gitignored) CAs"
    unzip -l "$ZIP" 2>/dev/null | grep -q ' post-fs-data\.sh$' && pass "--release zip has the module scripts" || fail "--release zip incomplete"
    echo "# local edit" >> "$T/repo/README.md"
    sh "$T/repo/tools/make-zip.sh" --release >/dev/null 2>&1 \
        && fail "--release accepted uncommitted changes" || pass "--release refuses uncommitted changes"
    $G checkout -q -- README.md
    $G add -f certs/ffff0001.0 && $G commit -qm "commit a CA"
    sh "$T/repo/tools/make-zip.sh" --release >/dev/null 2>&1 \
        && fail "--release shipped a committed CA" || pass "--release refuses a committed CA"
else
    echo "  skip --release checks (git not installed)"
fi

if [ "$FAILED" -eq 0 ]; then
    echo "PASS: $PASSES checks passed, 0 failed"
    exit 0
fi
echo "FAIL: $FAILED check(s) failed, $PASSES passed"
exit 1
