#!/system/bin/sh
# service.sh - late_start safety net. Rebuilds or repairs both trust stores
# when post-fs-data could not complete (APEX late, skipped script, reboot in
# the middle of a staging build). Never trusts a mount merely because some
# mount exists at the path: the source and every file are verified.
MODDIR=${0%/*}
. "$MODDIR/common.sh"

log "service.sh start (boot $BOOT_ID)"

n_custom=$(custom_count)
if [ "$n_custom" -eq 0 ]; then
    log "no custom certs staged, nothing to do"
    if mount_is_mitm "$APEX_CACERTS" || mount_is_mitm "$SYS_CACERTS"; then
        log "staged certs disappeared; restoring stock stores"
        remove_mitm_binds
        rm -rf "$WORK" "$STATE" 2>/dev/null
    fi
    exit 0
fi

repair_one() {  # $1 = staging dir, $2 = mount point, $3 = label
    if verify_store "$1" "$2"; then
        log "$3 store verified ($(count_certs "$2") certs)"
        return 0
    fi
    _why=$VREASON
    if mount_is_mitm "$2"; then
        log "$3 store unhealthy ($_why); removing our stale bind"
        unmount_mitm "$2" || log "WARN: cannot unmount $2"
    elif [ -n "$(mount_root "$2")" ]; then
        log "WARN: $3 store holds a foreign mount ($(mount_root "$2")); binding ours over it"
    elif [ -n "$_why" ]; then
        log "$3 store unhealthy ($_why)"
    fi
    if bind_store "$1" "$2"; then
        log "$3 store rebound and verified ($(count_certs "$2") certs)"
        return 0
    fi
    log "FATAL: $3 store repair failed ($VREASON)"
    return 1
}

tries=0
while [ "$tries" -lt "$RETRY_TRIES" ]; do
    tries=$((tries + 1))

    if ! state_matches_work; then
        log "staged stores missing or stale for boot $BOOT_ID; rebuilding from stock"
        # Reveal the real stock stores before copying. If our bind is still
        # on top, its source may already be deleted - unmount first.
        for mp in "$APEX_CACERTS" "$SYS_CACERTS"; do
            if mount_is_mitm "$mp"; then
                unmount_mitm "$mp" || log "WARN: cannot unmount $mp before rebuild"
            fi
        done
        if ! apex_ready; then
            log "apex store not populated yet (attempt $tries/$RETRY_TRIES); waiting ${RETRY_SLEEP}s"
            sleep "$RETRY_SLEEP"
            continue
        fi
        rm -rf "$WORK"
        if ! mkdir -p "$WORK"; then
            log "FATAL: cannot create $WORK"
            exit 0
        fi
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
        else
            log "FATAL: apex staging failed: $B_ERROR"
        fi
        if build_store "$SYS_CACERTS" "$WORK_SYS"; then
            S_STOCK=$B_STOCK
            S_ADD=$B_ADD
            S_OK=1
        else
            log "FATAL: system staging failed: $B_ERROR"
        fi
        if [ "$A_OK" -ne 1 ]; then
            rm -f "$STATE"
            log "apex store could not be staged; keeping stock (attempt $tries/$RETRY_TRIES)"
            sleep "$RETRY_SLEEP"
            continue
        fi
        write_state
        log "rebuilt staging: apex $A_STOCK+$A_ADD, system $S_STOCK+$S_ADD"
    fi

    ok=1
    repair_one "$WORK_APEX" "$APEX_CACERTS" apex || ok=0
    if [ "$S_OK" -eq 1 ]; then
        repair_one "$WORK_SYS" "$SYS_CACERTS" system || ok=0
    else
        ok=0
    fi
    if [ "$ok" -eq 1 ]; then
        log "service.sh: all stores healthy (apex $(count_certs "$APEX_CACERTS"), system $(count_certs "$SYS_CACERTS") certs)"
        exit 0
    fi
    [ "$tries" -lt "$RETRY_TRIES" ] && log "store repair incomplete (attempt $tries/$RETRY_TRIES); retrying in ${RETRY_SLEEP}s"
    sleep "$RETRY_SLEEP"
done

log "FATAL: stores still unhealthy after $RETRY_TRIES attempts (boot $BOOT_ID)"
exit 0
