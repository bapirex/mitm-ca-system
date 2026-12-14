#!/system/bin/sh
# action.sh - rescan /sdcard/mitm-certs for new CA files and stage them.
# Triggered from the KernelSU manager's Action button. Staged certs take
# effect after a reboot. Accepts .pem/.crt/.cer/.der and pre-hashed .0
# files. Every file, .0 included, is parsed by hash-cert.sh: the staged
# name is always the computed <subject_hash_old>.0 and the content is
# normalized PEM, so a misnamed or corrupt .0 can never be staged.
MODDIR=${0%/*}
umask 022   # KernelSU runs module scripts with umask 0
SRC=${MITM_SRC:-/sdcard/mitm-certs}

added=0
skipped=0
failed=0

mkdir -p "$MODDIR/certs"
for f in "$SRC"/*; do
    [ -f "$f" ] || continue
    base=${f##*/}
    out=$(sh "$MODDIR/hash-cert.sh" "$f" 2>/dev/null) || {
        echo "skip (not a certificate?): $f"
        failed=$((failed + 1))
        continue
    }
    case "$base" in
        *.0) [ "$base" = "$out" ] || echo "note: $base is named for a different subject hash; staging as $out" ;;
    esac
    tmp_out="$MODDIR/certs/.staging-$out"
    if ! sh "$MODDIR/hash-cert.sh" --pem-out "$tmp_out" "$f" >/dev/null 2>&1; then
        rm -f "$tmp_out"
        echo "failed: $f"
        failed=$((failed + 1))
        continue
    fi
    if [ -e "$MODDIR/certs/$out" ]; then
        # Compare certificates, not encodings: v1.1.0 wrote non-canonical
        # PEM line lengths, so normalize the staged copy before comparing.
        cur="$MODDIR/certs/.current-$out"
        if cmp -s "$tmp_out" "$MODDIR/certs/$out" || \
                { sh "$MODDIR/hash-cert.sh" --pem-out "$cur" "$MODDIR/certs/$out" >/dev/null 2>&1 \
                  && cmp -s "$tmp_out" "$cur"; }; then
            skipped=$((skipped + 1))
        else
            echo "skip (a different CA with the same hash is already staged as $out): $f"
            failed=$((failed + 1))
        fi
        rm -f "$tmp_out" "$cur"
        continue
    fi
    if mv "$tmp_out" "$MODDIR/certs/$out" 2>/dev/null; then
        chmod 644 "$MODDIR/certs/$out" 2>/dev/null
        chcon u:object_r:system_file:s0 "$MODDIR/certs/$out" 2>/dev/null || true
        echo "staged $base -> $out"
        added=$((added + 1))
    else
        rm -f "$tmp_out"
        echo "failed: $f"
        failed=$((failed + 1))
    fi
done

echo "done: $added staged, $skipped already present, $failed failed"
if [ "$added" -gt 0 ]; then
    echo "reboot to apply"
fi
exit 0
