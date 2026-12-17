#!/system/bin/sh
# shellcheck shell=sh
# Late-start service: Android 14-17 Conscrypt injection, FBE post-unlock sync,
# event-driven Live Sync (busybox inotifyd), and zygote mount reconciliation.

if [ -z "${ATUC_LIB_ONLY:-}" ] && [ -x /system/bin/sh ] && [ -z "${KSH_VERSION:-}" ]; then
    exec /system/bin/sh "$0" "$@"
fi
export PATH="/system/bin:/system/xbin:/vendor/bin:$PATH"

if [ -z "${ATUC_LIB_ONLY:-}" ] || [ -z "${MODDIR:-}" ]; then
    MODDIR="${0%/*}"
    case "$MODDIR" in
        ''|"$0") MODDIR="/data/adb/modules/trustusercerts" ;;
    esac
fi

# shellcheck disable=SC1091
. "$MODDIR/sh/common.sh"

WATCH_TAG="$MODULE_ID/service.sh"

stop_watcher() {
    _sw_pid=$(cat "$WATCH_PID_FILE" 2>/dev/null | tr -d ' \t\r\n')
    if [ -n "$_sw_pid" ] && pid_matches_cmd "$_sw_pid" "$WATCH_TAG"; then
        kill "$_sw_pid" 2>/dev/null
        sleep 1
        pid_matches_cmd "$_sw_pid" "$WATCH_TAG" && kill -9 "$_sw_pid" 2>/dev/null
    fi
    _sw_ipid=$(cat "$INOTIFYD_PID_FILE" 2>/dev/null | tr -d ' \t\r\n')
    if [ -n "$_sw_ipid" ] && pid_matches_cmd "$_sw_ipid" "inotifyd"; then
        kill "$_sw_ipid" 2>/dev/null
    fi
    rm -f "$WATCH_PID_FILE" "$INOTIFYD_PID_FILE" "$WATCH_FIFO" 2>/dev/null
    unset _sw_pid _sw_ipid
}

build_inotify_args() {
    _bi_args=""
    for _bi_u in "$USER_CERT_ROOT"/*; do
        [ -d "$_bi_u" ] || continue
        _bi_args="$_bi_args $_bi_u:nydm"
        [ -d "$_bi_u/cacerts-added" ] && _bi_args="$_bi_args $_bi_u/cacerts-added:nwdmyDM"
    done
    printf '%s' "$_bi_args"
    unset _bi_args _bi_u
}

start_inotifyd() {
    if [ -n "${EV_PID:-}" ] && pid_alive "$EV_PID"; then
        kill "$EV_PID" 2>/dev/null
        sleep 1
    fi
    _SI_LAST_ARGS=$(build_inotify_args)
    [ -n "$_SI_LAST_ARGS" ] || return 1
    # shellcheck disable=SC2086
    "$BUSYBOX" inotifyd - $_SI_LAST_ARGS >&3 2>/dev/null &
    EV_PID=$!
    printf '%s\n' "$EV_PID" >"$INOTIFYD_PID_FILE" 2>/dev/null
    sleep 1
    pid_alive "$EV_PID"
}

watcher_loop() {
    printf '%s\n' "$$" >"$WATCH_PID_FILE" 2>/dev/null
    trap 'rm -f "$WATCH_PID_FILE" "$INOTIFYD_PID_FILE" "$WATCH_FIFO"; [ -n "${EV_PID:-}" ] && kill "$EV_PID" 2>/dev/null; exit 0' TERM INT HUP

    if [ -n "$BUSYBOX" ] && has_bb_applet inotifyd && [ -n "$CMD_MKFIFO" ]; then
        rm -f "$WATCH_FIFO" 2>/dev/null
        # shellcheck disable=SC2086
        if $CMD_MKFIFO "$WATCH_FIFO" 2>/dev/null && [ -p "$WATCH_FIFO" ]; then
            exec 3<>"$WATCH_FIFO"
            if start_inotifyd; then
                log "Live Sync watcher started (event-driven inotifyd, pid=$$, ev_pid=$EV_PID)"
                while :; do
                    # Wait up to 60s for an event (zero CPU while idle)
                    # shellcheck disable=SC3045
                    if read -r -t 60 _wl_ev <&3; then
                        # Debounce burst (cap at 5s)
                        _wl_t0=0
                        # shellcheck disable=SC3045
                        while [ "$_wl_t0" -lt 5 ] && read -r -t 1 _wl_ev <&3; do
                            _wl_t0=$((_wl_t0 + 1))
                        done
                        log "User cert directory change detected; syncing"
                        sync_live_store
                        # Re-arm inotifyd if cacerts-added or a new user profile was created, or if inotifyd died
                        _wl_cur_args=$(build_inotify_args)
                        if [ "$_wl_cur_args" != "${_SI_LAST_ARGS:-}" ] || ! pid_alive "$EV_PID"; then
                            log "Re-arming inotifyd for updated user cert directories"
                            start_inotifyd || break
                        fi
                    else
                        # Periodic health check (60s): reconcile zygote if restarted
                        reconcile_zygote_mounts
                        _wl_cur_args=$(build_inotify_args)
                        if [ "$_wl_cur_args" != "${_SI_LAST_ARGS:-}" ] || ! pid_alive "$EV_PID"; then
                            log "WARN: inotifyd needs restart (exited or watch list changed)"
                            start_inotifyd || break
                        fi
                    fi
                done
            fi
            exec 3>&-
            rm -f "$WATCH_FIFO" 2>/dev/null
        fi
    fi

    # Fallback poll mode (30s interval) when busybox inotifyd is unavailable
    log "Live Sync watcher started (poll fallback, pid=$$)"
    _wl_prev=""
    while :; do
        _wl_cur=$(ls -la "$USER_CERT_ROOT"/*/cacerts-added 2>/dev/null)
        if [ -n "$_wl_prev" ] && [ "$_wl_cur" != "$_wl_prev" ]; then
            log "User cert change detected (poll); syncing"
            sync_live_store
        fi
        _wl_prev="$_wl_cur"
        reconcile_zygote_mounts
        sleep 30
    done
}

spawn_watcher() {
    stop_watcher
    if [ -n "$CMD_SETSID" ]; then
        # shellcheck disable=SC2086
        $CMD_SETSID /system/bin/sh "$MODDIR/service.sh" --watch </dev/null >/dev/null 2>&1 &
    elif [ -n "$CMD_NOHUP" ]; then
        # shellcheck disable=SC2086
        $CMD_NOHUP /system/bin/sh "$MODDIR/service.sh" --watch </dev/null >/dev/null 2>&1 &
    else
        /system/bin/sh "$MODDIR/service.sh" --watch </dev/null >/dev/null 2>&1 &
    fi
}

print_status() {
    _ps_sys=$(count_files "$SYS_CERT_DIR")
    _ps_apex=0
    has_apex_conscrypt && _ps_apex=$(count_files "$APEX_CERT_DIR")
    _ps_user=0
    for _ps_u in "$USER_CERT_ROOT"/*/cacerts-added; do
        [ -d "$_ps_u" ] || continue
        _ps_user=$((_ps_user + $(count_files "$_ps_u")))
    done
    _ps_z_ok=0
    _ps_z_tot=0
    for _ps_z in $(zygote_pids); do
        _ps_z_tot=$((_ps_z_tot + 1))
        if has_apex_conscrypt; then
            is_tmpfs_mounted_at "$_ps_z" "$APEX_CERT_DIR" && _ps_z_ok=$((_ps_z_ok + 1))
        else
            _ps_z_ok=$((_ps_z_ok + 1))
        fi
    done
    _ps_wpid=$(cat "$WATCH_PID_FILE" 2>/dev/null | tr -d ' \t\r\n')
    _ps_wstate="stopped"
    if [ -n "$_ps_wpid" ] && pid_matches_cmd "$_ps_wpid" "$WATCH_TAG"; then
        _ps_wstate="running (pid=$_ps_wpid)"
    fi
    _ps_blk="no"
    guard_is_blocked && _ps_blk="yes"

    printf 'SDK=%s\n' "$SDK"
    printf 'CONSCRYPT_APEX=%s\n' "$(has_apex_conscrypt && printf yes || printf no)"
    printf 'SYS_CERTS=%s\n' "$_ps_sys"
    # shellcheck disable=SC2012
    printf 'SYS_CTX=%s\n' "$(ls -Zd "$SYS_CERT_DIR" 2>/dev/null | sed 's/ .*//')"
    printf 'APEX_CERTS=%s\n' "$_ps_apex"
    if has_apex_conscrypt; then
        # shellcheck disable=SC2012
        printf 'APEX_CTX=%s\n' "$(ls -Zd "$APEX_CERT_DIR" 2>/dev/null | sed 's/ .*//')"
    fi
    printf 'USER_CERTS=%s\n' "$_ps_user"
    printf 'ZYGOTE_MOUNTS=%s/%s\n' "$_ps_z_ok" "$_ps_z_tot"
    printf 'WATCHER=%s\n' "$_ps_wstate"
    printf 'BOOTLOOP_BLOCKED=%s\n' "$_ps_blk"
}

boot_main() {
    log "=== AlwaysTrustUserCerts service.sh (SDK=$SDK) ==="

    _bm_wait=0
    while [ "$(getprop sys.boot_completed 2>/dev/null)" != "1" ]; do
        if [ "$_bm_wait" -ge "$BOOT_COMPLETION_TIMEOUT" ]; then
            log "ERROR: Timed out waiting for sys.boot_completed"
            return 1
        fi
        sleep 1
        _bm_wait=$((_bm_wait + 1))
    done

    if guard_is_blocked; then
        log "WARN: Bootloop guard is active; skipping service.sh injection"
        return 0
    fi

    if has_apex_conscrypt; then
        inject_certs
    else
        # SDK <= 33: refresh in case FBE user certs became readable after boot_completed
        sync_live_store
    fi

    # Boot completed and injection finished without crashing system_server -> reset guard
    guard_reset
    spawn_watcher
    log "Service initialization complete"
}

if [ -z "${ATUC_LIB_ONLY:-}" ]; then
    case "${1:-}" in
        --watch)
            watcher_loop
            ;;
        --inject)
            guard_reset
            inject_certs
            ;;
        --sync)
            guard_reset
            sync_live_store
            ;;
        --status)
            print_status
            ;;
        --reset-fail)
            guard_reset
            log "Bootloop guard manually reset"
            ;;
        --stop)
            stop_watcher
            ;;
        *)
            boot_main
            ;;
    esac
fi
