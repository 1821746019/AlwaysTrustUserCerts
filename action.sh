#!/system/bin/sh
# shellcheck shell=sh
# Module Action entrypoint: immediately sync user certificates and print status.

if [ -x /system/bin/sh ] && [ -z "${KSH_VERSION:-}" ]; then
    exec /system/bin/sh "$0" "$@"
fi
export PATH="/system/bin:/system/xbin:/vendor/bin:$PATH"

MODDIR="${0%/*}"
case "$MODDIR" in
    ''|"$0") MODDIR="/data/adb/modules/trustusercerts" ;;
esac

echo "Always Trust User Certificates - Syncing..."
/system/bin/sh "$MODDIR/service.sh" --sync
rc=$?
/system/bin/sh "$MODDIR/service.sh" --status
exit "$rc"
