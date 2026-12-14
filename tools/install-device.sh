#!/bin/sh
# install-device.sh [-r] [-s serial] [module-dir]
# Push this module directory onto a connected device and activate it as
# /data/adb/modules/mitm-ca-system. adb cannot write /data/adb, so the copy
# runs through /data/local/tmp and su, exactly like a manager install would.
#
#   tools/install-device.sh                 # install; print the reboot reminder
#   tools/install-device.sh -r              # install, then reboot
#   tools/install-device.sh -s SERIAL -r    # pick a device
#   tools/install-device.sh /path/to/module # another checkout
#
# certs/ must hold at least one staged <hash>.0 — tools/add-cert.sh stages
# PEM/DER certificates and computes the name on the host with openssl.
# Uninstall: remove /data/adb/modules/mitm-ca-system on the device + reboot
# (the bind mounts only exist while the module is active).
set -u

REBOOT=0
SERIAL_ARGS=""
SRC=""
while [ $# -gt 0 ]; do
    case "$1" in
        -r) REBOOT=1 ;;
        -s) [ $# -ge 2 ] || { echo "install-device: -s needs a serial" >&2; exit 1; }
            SERIAL_ARGS="-s $2"; shift ;;
        --) shift; break ;;
        -*) echo "install-device: unknown option $1" >&2; exit 1 ;;
        *) SRC="$1" ;;
    esac
    shift
done

die() { echo "install-device: $*" >&2; exit 1; }
command -v adb >/dev/null 2>&1 || die "adb not found in PATH"

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
MODDIR=${SRC:-"$HERE/.."}
MODDIR=$(CDPATH= cd -- "$MODDIR" && pwd)
TMP_SRC="/data/local/tmp/mitm-ca-install.$$"
MOD_DST=/data/adb/modules/mitm-ca-system

[ -f "$MODDIR/module.prop" ] || die "no module.prop in $MODDIR"
n_certs=$(ls "$MODDIR"/certs/*.0 2>/dev/null | wc -l)
[ "$n_certs" -gt 0 ] || die "no staged certs in $MODDIR/certs — run tools/add-cert.sh first"

# The destination must NOT exist: adb push nests the source inside an
# existing directory (dir/dir/…), which breaks the layout and dotfiles.
# The unique path also stays clear of the legacy work directory
# /data/local/tmp/mitm-ca-system that v1.0.0/v1.1.0 staged into.
adb $SERIAL_ARGS shell "rm -rf $TMP_SRC" >/dev/null 2>&1 || true

echo "install-device: pushing $MODDIR ($n_certs staged cert(s)) via $TMP_SRC"
adb $SERIAL_ARGS push "$MODDIR" "$TMP_SRC" >/dev/null || die "adb push failed"

# One su call: keep CAs staged on the device (Action button) that this copy
# does not ship, replace the installed module with this copy, drop VCS
# files, fix ownership, restore the executable bits adb push may flatten.
adb $SERIAL_ARGS shell "su -c 'for f in $MOD_DST/certs/*.0; do [ -f \$f ] || continue; [ -e $TMP_SRC/certs/\${f##*/} ] || cp \$f $TMP_SRC/certs/; done; rm -rf $MOD_DST && cp -a $TMP_SRC $MOD_DST && rm -rf $MOD_DST/.git $MOD_DST/.gitignore && chown -R root:root $MOD_DST && chmod 755 $MOD_DST/post-fs-data.sh $MOD_DST/service.sh $MOD_DST/action.sh $MOD_DST/customize.sh $MOD_DST/uninstall.sh $MOD_DST/hash-cert.sh; chmod 644 $MOD_DST/common.sh 2>/dev/null; true'" \
    || die "su install failed (is the device rooted with KernelSU?)"

if adb $SERIAL_ARGS shell "su -c 'test -f $MOD_DST/module.prop'" >/dev/null 2>&1; then
    echo "install-device: installed at $MOD_DST with $n_certs cert(s)"
else
    die "install did not verify"
fi
adb $SERIAL_ARGS shell "rm -rf $TMP_SRC" >/dev/null 2>&1 || true

if [ "$REBOOT" -eq 1 ]; then
    echo "install-device: rebooting to activate"
    adb $SERIAL_ARGS reboot
else
    echo "install-device: reboot the device to activate (modules bind-mount at boot)"
fi
