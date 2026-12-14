#!/system/bin/sh
# post-fs-data.sh - merge custom CA certs over both system trust stores.
# Runs pre-zygote (KernelSU blocks boot for at most 10 s here), so apps
# forked later inherit the merged view. Additive only: each store is
# rebuilt from ITS OWN stock directory, so store-specific stock certs are
# preserved; a staged file whose name collides with a *different* stock
# cert is skipped.
MODDIR=${0%/*}
. "$MODDIR/common.sh"

rotate_log
log "post-fs-data start (boot $BOOT_ID)"

n_custom=$(custom_count)
if [ "$n_custom" -eq 0 ]; then
    log "no custom certs staged, nothing to do"
    # A bind from an earlier run in this boot must not survive after the
    # certs were removed: put the stock stores back.
    remove_mitm_binds
    if ! mount_is_mitm "$APEX_CACERTS" && ! mount_is_mitm "$SYS_CACERTS"; then
        rm -rf "$WORK" "$STATE" 2>/dev/null
        remove_legacy_staging
    fi
    exit 0
fi

# A previous run in the same kernel boot (soft reboot, or a retried
# post-fs-data) may still have our bind in place, possibly from the legacy
# staging path of an older version. Remove it BEFORE touching the staging
# dirs: rm -rf of a live bind source is exactly what leaves the
# ".../deleted" empty store this module must never create.
for mp in "$APEX_CACERTS" "$SYS_CACERTS"; do
    if mount_is_mitm "$mp"; then
        if unmount_mitm "$mp"; then
            log "removed stale bind on $mp before rebuilding"
        else
            log "FATAL: cannot unmount stale bind on $mp; refusing to touch staging"
            exit 0
        fi
    elif foreign=$(mount_root "$mp"); then
        log "WARN: $mp already has a foreign mount ($foreign)"
    fi
done
remove_legacy_staging

# APEX may not be populated yet this early. Wait for a NON-EMPTY store:
# binding a store with zero stock certs is worse than no module at all.
# The wait is short because boot resumes after 10 s regardless.
i=0
while ! apex_ready; do
    [ "$i" -ge "$APEX_WAIT" ] && break
    sleep 1
    i=$((i + 1))
done
if ! apex_ready; then
    log "apex store still empty after ${i}s; leaving both stock stores untouched (service.sh will retry)"
    rm -f "$STATE"
    exit 0
fi

rm -rf "$WORK" || { log "FATAL: cannot clear $WORK"; exit 0; }
mkdir -p "$WORK" || { log "FATAL: cannot create $WORK"; exit 0; }
chmod 700 "$WORK" 2>/dev/null

A_OK=0
S_OK=0
A_STOCK=0
A_ADD=0
S_STOCK=0
S_ADD=0

if build_store "$APEX_CACERTS" "$WORK_APEX"; then
    A_STOCK=$B_STOCK
    A_ADD=$B_ADD
    A_OK=1
    log "staged apex store: $B_STOCK stock + $B_ADD added, $B_SKIP skipped"
else
    log "FATAL: apex staging failed: $B_ERROR"
fi
if build_store "$SYS_CACERTS" "$WORK_SYS"; then
    S_STOCK=$B_STOCK
    S_ADD=$B_ADD
    S_OK=1
    log "staged system store: $B_STOCK stock + $B_ADD added, $B_SKIP skipped"
else
    log "FATAL: system staging failed: $B_ERROR"
fi

if [ "$A_OK" -ne 1 ]; then
    log "FATAL: cannot stage the apex store; leaving both stock stores untouched"
    rm -rf "$WORK"
    rm -f "$STATE"
    exit 0
fi

# Record what was built before binding, so service.sh can reuse a complete
# store instead of recopying it when a bind was the only failure.
write_state

if bind_store "$WORK_APEX" "$APEX_CACERTS"; then
    log "apex store bound and verified ($A_STOCK stock + $A_ADD added, $((A_STOCK + A_ADD)) total)"
else
    log "FATAL: apex bind failed verification ($VREASON); stock store left in place"
fi
if [ "$S_OK" -eq 1 ]; then
    if bind_store "$WORK_SYS" "$SYS_CACERTS"; then
        log "system store bound and verified ($S_STOCK stock + $S_ADD added, $((S_STOCK + S_ADD)) total)"
    else
        log "FATAL: system bind failed verification ($VREASON); stock store left in place"
    fi
else
    log "WARN: system store not staged; service.sh will retry it"
fi

exit 0
