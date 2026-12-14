#!/system/bin/sh
# customize.sh - runs at module install time (KernelSU BusyBox ash).
# Shellcheck note: MODPATH/MODDIR-style vars are provided by the installer.
ui_print "- MITM CA System Trust: setting permissions"
set_perm_recursive "$MODPATH/certs" 0 0 0755 0644
set_perm "$MODPATH/common.sh" 0 0 0644
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/hash-cert.sh" 0 0 0755
ui_print "- stage CA files via tools/add-cert.sh (laptop) or drop them"
ui_print "  into /sdcard/mitm-certs and tap Action, then reboot"
