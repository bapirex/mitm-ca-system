#!/system/bin/sh
# uninstall.sh - remove this module's bind mounts and staging data now, so a
# same-session uninstall cannot leave a degraded store behind. The binds
# would vanish at reboot anyway; this just makes removal immediate.
MODDIR=${0%/*}
[ -f "$MODDIR/common.sh" ] || exit 0
. "$MODDIR/common.sh"

for mp in "$APEX_CACERTS" "$SYS_CACERTS"; do
    if mount_is_mitm "$mp"; then
        if unmount_mitm "$mp"; then
            log "uninstall: unmounted $mp"
        else
            log "uninstall: WARN could not unmount $mp"
        fi
    fi
done
rm -rf "$WORK" "$STATE" "$STATE".* 2>/dev/null
log "uninstall: staging removed; stock trust stores restored"
exit 0
