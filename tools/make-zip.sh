#!/bin/sh
# make-zip.sh [--release] - build a flashable module zip from this repo.
#
#   tools/make-zip.sh            -> personal build: ships the CAs in certs/
#   tools/make-zip.sh --release  -> public build: built from the committed
#                                   tree only (git archive HEAD), refuses
#                                   uncommitted changes, never ships a CA
#
# Output: mitm-ca-system-<version>.zip in the repo root.
set -u
RELEASE=0
case "${1:-}" in
    --release) RELEASE=1 ;;
    "") ;;
    *) echo "usage: make-zip.sh [--release]" >&2; exit 2 ;;
esac

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
VER=$(sed -n 's/^version=//p' "$ROOT/module.prop" | head -n 1)
[ -n "$VER" ] || { echo "make-zip: cannot read version" >&2; exit 1; }
OUT="$ROOT/mitm-ca-system-$VER.zip"
FILES="module.prop common.sh post-fs-data.sh service.sh action.sh customize.sh
uninstall.sh hash-cert.sh tools certs README.md LICENSE"

SRC=$ROOT
if [ "$RELEASE" -eq 1 ]; then
    command -v git >/dev/null 2>&1 || { echo "make-zip: --release needs git" >&2; exit 1; }
    (cd "$ROOT" && git diff --quiet HEAD -- && git diff --cached --quiet) \
        || { echo "make-zip: --release refuses uncommitted changes" >&2; exit 1; }
    STAGE=$(mktemp -d "${TMPDIR:-/tmp}/mitm-release.XXXXXX") || exit 1
    trap 'rm -rf "$STAGE"' EXIT INT TERM
    # shellcheck disable=SC2086
    (cd "$ROOT" && git archive HEAD $FILES) | (cd "$STAGE" && tar xf -) \
        || { echo "make-zip: git archive failed" >&2; exit 1; }
    if ls "$STAGE"/certs/*.0 >/dev/null 2>&1; then
        echo "make-zip: --release found a CA certificate in the committed certs/; refusing" >&2
        exit 1
    fi
    SRC=$STAGE
fi

rm -f "$OUT"
# shellcheck disable=SC2086
(cd "$SRC" && zip -r9 "$OUT" $FILES -x '*/.DS_Store' >/dev/null) || exit 1
if [ "$RELEASE" -eq 1 ] && unzip -l "$OUT" | grep -q 'certs/[^/]*\.0$'; then
    rm -f "$OUT"
    echo "make-zip: release zip would contain a CA certificate; refusing" >&2
    exit 1
fi
echo "built: $OUT"
unzip -l "$OUT" | tail -n 18
