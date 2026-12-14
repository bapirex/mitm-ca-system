#!/bin/sh
# add-cert.sh - host-side helper (macOS/Linux, needs openssl).
# Normalizes a CA certificate (PEM or DER) and stages it, correctly named,
# into the module's certs/ directory. Re-run make-zip.sh and reinstall.
#
#   tools/add-cert.sh ~/Downloads/charles-proxy-ssl-cert.cer
#
# Accepts: .pem .crt .cer .der (PEM armor or raw DER, first cert wins).
set -u

die() { echo "add-cert: $*" >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || die "openssl not found in PATH"

[ $# -ge 1 ] || die "usage: add-cert.sh <cert-file> [module-dir]"
SRC=$1
[ -f "$SRC" ] || die "not found: $SRC"

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MODDIR=${2:-"$HERE/.."}
[ -d "$MODDIR/certs" ] || die "no certs/ dir in module dir: $MODDIR"

# PEM or DER?
if grep -q -- '-----BEGIN CERTIFICATE-----' "$SRC" 2>/dev/null; then
    INFORM=pem
else
    INFORM=der
fi
HASH=$(openssl x509 -inform "$INFORM" -in "$SRC" -noout -subject_hash_old 2>/dev/null) \
    || die "not a parseable X.509 certificate: $SRC"
NAME="$HASH.0"
if [ -e "$MODDIR/certs/$NAME" ]; then
    TMPNORM=$(mktemp) || die "mktemp failed"
    trap 'rm -f "$TMPNORM"' EXIT INT TERM
    openssl x509 -inform "$INFORM" -in "$SRC" -out "$TMPNORM" 2>/dev/null \
        || die "conversion failed"
    if cmp -s "$MODDIR/certs/$NAME" "$TMPNORM"; then
        echo "already staged: certs/$NAME"
        rm -f "$TMPNORM"
        trap - EXIT INT TERM
        exit 0
    fi
    rm -f "$TMPNORM"
    trap - EXIT INT TERM
    die "name collision with different content: certs/$NAME (refusing to overwrite)"
fi
openssl x509 -inform "$INFORM" -in "$SRC" -out "$MODDIR/certs/$NAME" 2>/dev/null \
    || die "conversion failed"
chmod 644 "$MODDIR/certs/$NAME"
echo "staged: certs/$NAME  (re-zip + reinstall, then reboot)"
