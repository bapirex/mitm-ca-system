#!/system/bin/sh
# action.sh - rescan /sdcard/mitm-certs for new CA files and stage them.
# Triggered from the KernelSU manager's Action button. Staged certs take
# effect after a reboot. Accepts .pem/.crt/.cer/.der and pre-hashed .0 files.
MODDIR=${0%/*}
SRC=${MITM_SRC:-/sdcard/mitm-certs}

added=0
skipped=0
failed=0

mkdir -p "$MODDIR/certs"
for f in "$SRC"/*; do
    [ -f "$f" ] || continue
    base=$(basename "$f")
    case "$base" in
        *.0)
            if [ -e "$MODDIR/certs/$base" ]; then
                skipped=$((skipped + 1))
            elif cp "$f" "$MODDIR/certs/$base" 2>/dev/null; then
                chmod 644 "$MODDIR/certs/$base" 2>/dev/null
                chcon u:object_r:system_file:s0 "$MODDIR/certs/$base" 2>/dev/null || true
                added=$((added + 1))
            else
                failed=$((failed + 1))
            fi
            ;;
        *)
            out=$("$MODDIR/hash-cert.sh" "$f" 2>/dev/null) || {
                echo "skip (not a certificate?): $f"
                failed=$((failed + 1))
                continue
            }
            if [ -e "$MODDIR/certs/$out" ]; then
                skipped=$((skipped + 1))
            else
                tmp_out="$MODDIR/certs/.staging-$out"
                if "$MODDIR/hash-cert.sh" --pem-out "$tmp_out" "$f" >/dev/null 2>&1 \
                        && mv "$tmp_out" "$MODDIR/certs/$out" 2>/dev/null; then
                    chmod 644 "$MODDIR/certs/$out" 2>/dev/null
                    chcon u:object_r:system_file:s0 "$MODDIR/certs/$out" 2>/dev/null || true
                    echo "staged $base -> $out"
                    added=$((added + 1))
                else
                    rm -f "$tmp_out"
                    echo "failed: $f"
                    failed=$((failed + 1))
                fi
            fi
            ;;
    esac
done

echo "done: $added staged, $skipped already present, $failed failed"
if [ "$added" -gt 0 ]; then
    echo "reboot to apply"
fi
exit 0
