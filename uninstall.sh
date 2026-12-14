#!/system/bin/sh
# uninstall.sh - KernelSU runs this when it removes the module, which
# happens at the next boot after "Uninstall" is tapped. It unmounts any of
# our binds that exist at that point and removes all staging data, current
# and legacy. Running it by hand (su -c sh .../uninstall.sh) restores the
# stock stores immediately, in the running session.
MODDIR=${0%/*}
umask 022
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
if mount_is_mitm "$APEX_CACERTS" || mount_is_mitm "$SYS_CACERTS"; then
    log "uninstall: a bind is still mounted; staging kept so it is not emptied (gone after reboot)"
    exit 0
fi
rm -rf "$WORK" "$STATE" "$STATE".* 2>/dev/null
remove_legacy_staging
log "uninstall: staging removed; stock trust stores restored"
exit 0
