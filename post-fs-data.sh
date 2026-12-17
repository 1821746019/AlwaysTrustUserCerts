#!/system/bin/sh
# shellcheck shell=sh
# Early boot stage: bootloop guard + SDK <= 33 injection.
# On Android 14+ (Conscrypt APEX), injection runs in service.sh after APEX & zygote settle.

if [ -z "${ATUC_LIB_ONLY:-}" ] && [ -x /system/bin/sh ] && [ -z "${KSH_VERSION:-}" ]; then
    exec /system/bin/sh "$0" "$@"
fi
export PATH="/system/bin:/system/xbin:/vendor/bin:$PATH"

MODDIR="${0%/*}"
case "$MODDIR" in
    ''|"$0") MODDIR="/data/adb/modules/trustusercerts" ;;
esac

# shellcheck disable=SC1091
. "$MODDIR/sh/common.sh"

main() {
    mkdir -p "$DATA_DIR" "$LOCK_DIR" 2>/dev/null
    rm -rf "$LOCK_DIR"/*.lock 2>/dev/null
    rm -f "$WATCH_PID_FILE" "$INOTIFYD_PID_FILE" "$WATCH_FIFO" 2>/dev/null

    # Clean legacy Magic Mount directories if upgraded from <= v1.3
    rm -rf "$MODDIR/system" "$MODDIR/apex" 2>/dev/null

    log_rotate
    log "=== AlwaysTrustUserCerts post-fs-data (SDK=$SDK) ==="

    _fc=$(read_fail_count)
    if [ "$_fc" -ge "$FAIL_LIMIT" ]; then
        log "ERROR: Boot fail counter=$_fc (limit=$FAIL_LIMIT) - injection disabled by bootloop guard."
        log "Run module Action or 'sh $MODDIR/service.sh --reset-fail' to re-enable."
        printf '%s\n' "$_fc" >"$BLOCK_MARKER" 2>/dev/null
        return 0
    fi

    write_fail_count $((_fc + 1))
    rm -f "$BLOCK_MARKER" 2>/dev/null

    if ! has_apex_conscrypt && [ "$SDK" -le 33 ]; then
        log "Non-APEX device (SDK=$SDK): injecting in post-fs-data"
        inject_certs || log "WARN: post-fs-data inject failed; will retry in service.sh"
    else
        log "Conscrypt APEX device (SDK=$SDK): deferring injection to service.sh"
    fi
}

[ -n "${ATUC_LIB_ONLY:-}" ] || main
