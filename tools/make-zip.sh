#!/bin/sh
# make-zip.sh - build a flashable module zip from this repo.
# Usage: tools/make-zip.sh   -> mitm-ca-system-v<version>.zip (repo root)
set -u
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
ROOT=$(CDPATH= cd -- "$HERE/.." && pwd)
VER=$(sed -n 's/^version=//p' "$ROOT/module.prop" | head -n 1)
[ -n "$VER" ] || { echo "make-zip: cannot read version" >&2; exit 1; }
OUT="$ROOT/mitm-ca-system-$VER.zip"
rm -f "$OUT"
(cd "$ROOT" && zip -r9 "$OUT" module.prop post-fs-data.sh service.sh \
    action.sh customize.sh uninstall.sh hash-cert.sh tools certs README.md LICENSE \
    -x 'certs/*.0' '*/.DS_Store' >/dev/null) || exit 1
echo "built: $OUT"
unzip -l "$OUT" | tail -n 15
