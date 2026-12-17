#!/system/bin/sh
# shellcheck shell=sh
# Magisk / KernelSU / APatch installer customization script

# shellcheck disable=SC2034
SKIPUNZIP=0

DATA_DIR="/data/adb/trustusercerts"

ui_print "****************************************"
ui_print "  Always Trust User Certificates"
ui_print "  Android 7 - 17 | Magisk/KSU/APatch"
ui_print "****************************************"

# Prepare root-only state directory
mkdir -p "$DATA_DIR/locks" "$DATA_DIR/stage" "$DATA_DIR/base_certs"
chmod 0700 "$DATA_DIR"

# Reset bootloop guard on fresh install/upgrade
printf '0\n' >"$DATA_DIR/boot_fail_count"
rm -f "$DATA_DIR/blocked" 2>/dev/null
rm -rf "$DATA_DIR/locks"/*.lock 2>/dev/null

# Remove any legacy static mount directories
rm -rf "$MODPATH/system" "$MODPATH/apex" 2>/dev/null

# Warn if conflicting CA modules are enabled
for _cmod in MoveCertificate trust-user-certs adguardcert; do
    if [ -d "/data/adb/modules/$_cmod" ] && [ ! -f "/data/adb/modules/$_cmod/disable" ] && [ ! -f "/data/adb/modules/$_cmod/remove" ]; then
        ui_print "! WARNING: Conflicting module detected: $_cmod"
        ui_print "! Disable $_cmod to avoid competing /apex/com.android.conscrypt/cacerts mounts."
    fi
done
unset _cmod

# Set permissions
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/post-fs-data.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/action.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755
set_perm "$MODPATH/sh/common.sh" 0 0 0755

SDK="$(getprop ro.build.version.sdk 2>/dev/null)"
case "$SDK" in
    ''|*[!0-9]*) SDK=0 ;;
esac
if [ "$SDK" -ge 37 ]; then
    ui_print "! NOTE: Android 17+ enforces Certificate Transparency (CT) for targetSdk>=37 apps."
    ui_print "! Your MitM proxy must also provide SCTs + CT log list injection for those apps."
fi

ui_print "- Installation complete. Reboot (or run module Action) to activate."
