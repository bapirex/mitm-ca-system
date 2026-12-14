#!/system/bin/sh
# customize.sh - runs at module install time (KernelSU BusyBox ash).
# Shellcheck note: MODPATH/MODID are provided by the installer.
ui_print "- MITM CA System Trust: setting permissions"

# An update replaces the whole module directory, which would drop CAs that
# were staged on the device through the Action button. Carry them over:
# every <hash>.0 in the installed copy that this zip does not ship.
OLD_CERTS=${MITM_OLD_CERTS:-/data/adb/modules/${MODID:-mitm-ca-system}/certs}
kept=0
mkdir -p "$MODPATH/certs"
for f in "$OLD_CERTS"/*.0; do
    [ -f "$f" ] || continue
    [ -e "$MODPATH/certs/${f##*/}" ] && continue
    cp "$f" "$MODPATH/certs/" 2>/dev/null && kept=$((kept + 1))
done
[ "$kept" -gt 0 ] && ui_print "- kept $kept CA(s) staged by the previous install"

set_perm_recursive "$MODPATH/certs" 0 0 0755 0644
set_perm "$MODPATH/common.sh" 0 0 0644
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/hash-cert.sh" 0 0 0755
ui_print "- stage CA files via tools/add-cert.sh (laptop) or drop them"
ui_print "  into /sdcard/mitm-certs and tap Action, then reboot"
