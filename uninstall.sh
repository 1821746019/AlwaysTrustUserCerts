#!/system/bin/sh
# shellcheck shell=sh
# Clean up watcher, temporary mount, and module state on uninstall.

DATA_DIR="/data/adb/trustusercerts"

pid_matches() {
    case "$1" in ''|0|*[!0-9]*) return 1 ;; esac
    [ -r "/proc/$1/cmdline" ] || return 1
    tr '\000' ' ' <"/proc/$1/cmdline" 2>/dev/null | grep -q -F -- "$2"
}

WPID=$(cat "$DATA_DIR/watcher.pid" 2>/dev/null | tr -d ' \t\r\n')
if pid_matches "$WPID" "trustusercerts/service.sh"; then
    kill "$WPID" 2>/dev/null
    sleep 1
    pid_matches "$WPID" "trustusercerts/service.sh" && kill -9 "$WPID" 2>/dev/null
fi

IPID=$(cat "$DATA_DIR/inotifyd.pid" 2>/dev/null | tr -d ' \t\r\n')
if pid_matches "$IPID" "inotifyd"; then
    kill "$IPID" 2>/dev/null
fi

umount -l /mnt/atuc_stage 2>/dev/null
grep -q " /mnt/atuc_stage " /proc/mounts 2>/dev/null || rmdir /mnt/atuc_stage 2>/dev/null

rm -rf "$DATA_DIR"
