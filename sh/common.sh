#!/system/bin/sh
# shellcheck shell=sh disable=SC2034,SC2016,SC2012
# Shared runtime library for AlwaysTrustUserCerts.
# SC2034: variables consumed by sourcing scripts; SC2016: awk/nsenter single-quoted programs; SC2012: ls -Zd for SELinux context.
# Strictly POSIX sh (compatible with Android mksh, busybox ash, dash).

MODULE_ID="trustusercerts"
MODDIR="${MODDIR:-/data/adb/modules/$MODULE_ID}"

# Parameterizable paths for on-device execution and unit tests
DATA_DIR="${ATUC_DATA_DIR:-/data/adb/$MODULE_ID}"
LOG_FILE="${ATUC_LOG_FILE:-$DATA_DIR/module.log}"
LOCK_DIR="$DATA_DIR/locks"
STAGE_DIR="$DATA_DIR/stage"
BASE_CERT_DIR="$DATA_DIR/base_certs"
FAIL_FILE="$DATA_DIR/boot_fail_count"
BLOCK_MARKER="$DATA_DIR/blocked"
STATS_FILE="$DATA_DIR/stats"
WATCH_PID_FILE="$DATA_DIR/watcher.pid"
INOTIFYD_PID_FILE="$DATA_DIR/inotifyd.pid"
WATCH_FIFO="$DATA_DIR/watch.fifo"

SYS_CERT_DIR="${ATUC_SYS_CERT_DIR:-/system/etc/security/cacerts}"
APEX_BASE="${ATUC_APEX_BASE:-/apex}"
APEX_CERT_DIR="$APEX_BASE/com.android.conscrypt/cacerts"
USER_CERT_ROOT="${ATUC_USER_CERT_ROOT:-/data/misc/user}"
PROC_DIR="${ATUC_PROC_DIR:-/proc}"
TEMP_MOUNT="${ATUC_TEMP_MOUNT:-/mnt/atuc_stage}"

FAIL_LIMIT="${ATUC_FAIL_LIMIT:-3}"
MIN_CERT_COUNT="${ATUC_MIN_CERT_COUNT:-10}"
LOG_MAX_BYTES=262144
LOG_KEEP_LINES=300
BOOT_COMPLETION_TIMEOUT=300

# AdGuard compatibility constants
ADGUARD_PERSONAL_HASH="0f4ed297"
ADGUARD_INTERMEDIATE_HASH="47ec1af8"
ADGUARD_INTERMEDIATE_TEXT="Guard Personal Intermediate"

# Resolve Android SDK level (overrideable for tests)
if [ -n "${ATUC_SDK:-}" ]; then
    SDK="$ATUC_SDK"
else
    SDK="$(getprop ro.build.version.sdk 2>/dev/null)"
fi
case "$SDK" in
    ''|*[!0-9]*) SDK=0 ;;
esac

# Discover busybox across Magisk / KernelSU / APatch
BUSYBOX=""
for _bb_cand in \
    /data/adb/magisk/busybox \
    /data/adb/ksu/bin/busybox \
    /data/adb/ap/bin/busybox \
    /data/adb/modules/busybox-ndk/system/bin/busybox \
    /system/bin/busybox \
    /system/xbin/busybox; do
    if [ -x "$_bb_cand" ] && "$_bb_cand" echo >/dev/null 2>&1; then
        BUSYBOX="$_bb_cand"
        break
    fi
done
unset _bb_cand

_BB_APPLETS=""
if [ -n "$BUSYBOX" ]; then
    _BB_APPLETS=$("$BUSYBOX" --list 2>/dev/null)
fi

has_bb_applet() {
    [ -n "$_BB_APPLETS" ] || return 1
    printf '%s\n' "$_BB_APPLETS" | grep -qx "$1"
}

resolve_cmd() {
    if command -v "$1" >/dev/null 2>&1; then
        command -v "$1"
        return 0
    fi
    if [ -n "$BUSYBOX" ] && has_bb_applet "$1"; then
        printf '%s %s' "$BUSYBOX" "$1"
        return 0
    fi
    return 1
}

CMD_MOUNT="${ATUC_CMD_MOUNT:-$(resolve_cmd mount 2>/dev/null || printf '/system/bin/mount')}"
CMD_UMOUNT="${ATUC_CMD_UMOUNT:-$(resolve_cmd umount 2>/dev/null || printf '/system/bin/umount')}"
CMD_NSENTER="${ATUC_CMD_NSENTER:-$(resolve_cmd nsenter 2>/dev/null || true)}"
CMD_BASE64="${ATUC_CMD_BASE64:-$(resolve_cmd base64 2>/dev/null || true)}"
CMD_AWK="${ATUC_CMD_AWK:-$(resolve_cmd awk 2>/dev/null || true)}"
CMD_CHCON="${ATUC_CMD_CHCON:-$(resolve_cmd chcon 2>/dev/null || true)}"
CMD_STAT="${ATUC_CMD_STAT:-$(resolve_cmd stat 2>/dev/null || true)}"
CMD_MKFIFO="${ATUC_CMD_MKFIFO:-$(resolve_cmd mkfifo 2>/dev/null || true)}"
CMD_SETSID="${ATUC_CMD_SETSID:-$(resolve_cmd setsid 2>/dev/null || true)}"
CMD_NOHUP="${ATUC_CMD_NOHUP:-$(resolve_cmd nohup 2>/dev/null || true)}"

# ── Logging ───────────────────────────────────────────────────────────────────
log() {
    mkdir -p "${LOG_FILE%/*}" 2>/dev/null
    printf '%s %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$*" >>"$LOG_FILE" 2>/dev/null
    if [ -d "$MODDIR" ] && [ -w "$MODDIR" ] && [ "$LOG_FILE" != "$MODDIR/log.txt" ]; then
        printf '%s %s\n' "$(date '+%m-%d %H:%M:%S' 2>/dev/null)" "$*" >>"$MODDIR/log.txt" 2>/dev/null
    fi
    return 0
}

log_rotate() {
    [ -f "$LOG_FILE" ] || return 0
    _lr_sz=$(wc -c <"$LOG_FILE" 2>/dev/null | tr -d ' \t\r\n')
    case "$_lr_sz" in
        ''|*[!0-9]*) unset _lr_sz; return 0 ;;
    esac
    if [ "$_lr_sz" -gt "$LOG_MAX_BYTES" ]; then
        if tail -n "$LOG_KEEP_LINES" "$LOG_FILE" >"$LOG_FILE.tmp" 2>/dev/null; then
            mv -f "$LOG_FILE.tmp" "$LOG_FILE" 2>/dev/null
        else
            rm -f "$LOG_FILE.tmp" 2>/dev/null
        fi
    fi
    unset _lr_sz
    return 0
}

# ── Bootloop Guard ────────────────────────────────────────────────────────────
read_fail_count() {
    _fc=$(cat "$FAIL_FILE" 2>/dev/null | tr -d ' \t\r\n')
    case "$_fc" in
        ''|*[!0-9]*) _fc=0 ;;
    esac
    printf '%s\n' "$_fc"
    unset _fc
}

write_fail_count() {
    mkdir -p "$DATA_DIR" 2>/dev/null || return 1
    _wf_tmp="$FAIL_FILE.tmp.$$"
    if printf '%s\n' "$1" >"$_wf_tmp" 2>/dev/null && mv -f "$_wf_tmp" "$FAIL_FILE" 2>/dev/null; then
        unset _wf_tmp
        return 0
    fi
    rm -f "$_wf_tmp" 2>/dev/null
    unset _wf_tmp
    return 1
}

guard_is_blocked() {
    [ -f "$BLOCK_MARKER" ] && return 0
    _gb_c=$(read_fail_count)
    [ "$_gb_c" -ge "$FAIL_LIMIT" ]
    _gb_rc=$?
    unset _gb_c
    return "$_gb_rc"
}

guard_reset() {
    rm -f "$BLOCK_MARKER" 2>/dev/null
    write_fail_count 0
}

# ── Locking (atomic mkdir) ────────────────────────────────────────────────────
pid_alive() {
    case "$1" in ''|0|*[!0-9]*) return 1 ;; esac
    [ -r "$PROC_DIR/$1/stat" ] || return 1
    { read -r _pa_st <"$PROC_DIR/$1/stat"; } 2>/dev/null || return 1
    _pa_st="${_pa_st##*) }"
    case "$_pa_st" in
        Z*|X*|'') unset _pa_st; return 1 ;;
    esac
    unset _pa_st
    return 0
}

pid_matches_cmd() {
    pid_alive "$1" || return 1
    [ -r "$PROC_DIR/$1/cmdline" ] || return 1
    tr '\000' ' ' <"$PROC_DIR/$1/cmdline" 2>/dev/null | grep -q -F -- "$2"
}

lock_acquire() {
    _lk_path="$1"
    _lk_timeout="${2:-15}"
    _lk_i=0
    mkdir -p "$LOCK_DIR" 2>/dev/null
    while ! mkdir "$_lk_path" 2>/dev/null; do
        _lk_i=$((_lk_i + 1))
        if [ "$_lk_i" -gt "$_lk_timeout" ]; then
            unset _lk_path _lk_timeout _lk_i _lk_owner
            return 1
        fi
        _lk_owner=$(cat "$_lk_path/pid" 2>/dev/null | tr -d ' \t\r\n')
        if [ -n "$_lk_owner" ] && ! pid_matches_cmd "$_lk_owner" "$MODULE_ID"; then
            rm -rf "$_lk_path" 2>/dev/null
            continue
        fi
        sleep 1
    done
    printf '%s\n' "$$" >"$_lk_path/pid" 2>/dev/null
    unset _lk_path _lk_timeout _lk_i _lk_owner
    return 0
}

lock_release() {
    rm -rf "$1" 2>/dev/null
    return 0
}

# ── Certificate Helpers ───────────────────────────────────────────────────────
count_files() {
    [ -d "$1" ] || { printf '0\n'; return 0; }
    _cf_n=0
    for _cf_f in "$1"/*; do
        [ -f "$_cf_f" ] && [ ! -L "$_cf_f" ] || continue
        _cf_n=$((_cf_n + 1))
    done
    printf '%s\n' "$_cf_n"
    unset _cf_n _cf_f
}

# Wrap base64 to 64 columns without requiring external `fold` (missing on ColorOS/toybox)
encode_base64_64() {
    _eb_src="$1"
    [ -n "$CMD_BASE64" ] || return 1
    # Try base64 -w 64 (supported by GNU coreutils and toybox >= 0.8)
    # shellcheck disable=SC2086
    if _eb_out=$($CMD_BASE64 -w 64 <"$_eb_src" 2>/dev/null) && [ -n "$_eb_out" ]; then
        printf '%s\n' "$_eb_out"
        unset _eb_src _eb_out
        return 0
    fi
    # Fallback: strip newlines and wrap with awk (or busybox fold)
    if [ -n "$CMD_AWK" ]; then
        # shellcheck disable=SC2086
        $CMD_BASE64 <"$_eb_src" 2>/dev/null | tr -d '\r\n' | $CMD_AWK '
            { for (i = 1; i <= length($0); i += 64) print substr($0, i, 64) }'
        _eb_rc=$?
        unset _eb_src _eb_out
        return "$_eb_rc"
    fi
    if [ -n "$BUSYBOX" ] && has_bb_applet fold; then
        # shellcheck disable=SC2086
        $CMD_BASE64 <"$_eb_src" 2>/dev/null | tr -d '\r\n' | "$BUSYBOX" fold -w 64
        printf '\n'
        unset _eb_src _eb_out
        return 0
    fi
    unset _eb_src _eb_out
    return 1
}

# Android stores user CAs as DER, while BoringSSL/Flutter/Dart reads PEM directly.
# Java/Conscrypt TrustedCertificateStore accepts both DER and PEM.
copy_cert_as_pem() {
    _cp_src="$1"
    _cp_dst="$2"
    [ -f "$_cp_src" ] && [ ! -L "$_cp_src" ] || return 1
    if grep -q -- "-----BEGIN CERTIFICATE-----" "$_cp_src" 2>/dev/null; then
        cp -f "$_cp_src" "$_cp_dst"
        _cp_rc=$?
        unset _cp_src _cp_dst
        return "$_cp_rc"
    fi
    _cp_b64=$(encode_base64_64 "$_cp_src") || {
        unset _cp_src _cp_dst _cp_b64
        return 1
    }
    [ -n "$_cp_b64" ] || {
        unset _cp_src _cp_dst _cp_b64
        return 1
    }
    {
        printf '%s\n' "-----BEGIN CERTIFICATE-----"
        printf '%s\n' "$_cp_b64"
        printf '%s\n' "-----END CERTIFICATE-----"
    } >"$_cp_dst"
    _cp_rc=$?
    unset _cp_src _cp_dst _cp_b64
    return "$_cp_rc"
}

is_adguard_personal() {
    case "${1##*/}" in
        "$ADGUARD_PERSONAL_HASH".*) return 0 ;;
    esac
    return 1
}

is_adguard_intermediate() {
    _ai_file="$1"
    case "${_ai_file##*/}" in
        "$ADGUARD_INTERMEDIATE_HASH".*) unset _ai_file; return 0 ;;
    esac
    if grep -q -- "$ADGUARD_INTERMEDIATE_TEXT" "$_ai_file" 2>/dev/null; then
        unset _ai_file
        return 0
    fi
    if [ -n "$CMD_BASE64" ] && grep -q -- "-----BEGIN CERTIFICATE-----" "$_ai_file" 2>/dev/null; then
        # shellcheck disable=SC2086
        if sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' "$_ai_file" 2>/dev/null | \
            grep -v -- '-----' | tr -d '\r\n' | $CMD_BASE64 -d 2>/dev/null | \
            grep -q -- "$ADGUARD_INTERMEDIATE_TEXT"; then
            unset _ai_file
            return 0
        fi
    fi
    unset _ai_file
    return 1
}

# Copy cert into dst_dir as PEM without overwriting a different cert of same name
stage_cert_dedup() {
    _sc_src="$1"
    _sc_dst_dir="$2"
    _sc_name="${3:-${_sc_src##*/}}"
    _sc_tmp="$_sc_dst_dir/.tmp.$$"
    if ! copy_cert_as_pem "$_sc_src" "$_sc_tmp"; then
        rm -f "$_sc_tmp" 2>/dev/null
        unset _sc_src _sc_dst_dir _sc_name _sc_tmp
        return 1
    fi
    _sc_target="$_sc_dst_dir/$_sc_name"
    if [ -e "$_sc_target" ]; then
        if cmp -s "$_sc_tmp" "$_sc_target" 2>/dev/null; then
            rm -f "$_sc_tmp" 2>/dev/null
            unset _sc_src _sc_dst_dir _sc_name _sc_tmp _sc_target
            return 0
        fi
        case "$_sc_name" in
            *.*) _sc_base="${_sc_name%.*}" ;;
            *)   _sc_base="$_sc_name" ;;
        esac
        _sc_idx=1
        _sc_target="$_sc_dst_dir/$_sc_base.$_sc_idx"
        while [ -e "$_sc_target" ]; do
            if cmp -s "$_sc_tmp" "$_sc_target" 2>/dev/null; then
                rm -f "$_sc_tmp" 2>/dev/null
                unset _sc_src _sc_dst_dir _sc_name _sc_tmp _sc_target _sc_base _sc_idx
                return 0
            fi
            _sc_idx=$((_sc_idx + 1))
            _sc_target="$_sc_dst_dir/$_sc_base.$_sc_idx"
        done
        unset _sc_base _sc_idx
    fi
    mv -f "$_sc_tmp" "$_sc_target"
    _sc_rc=$?
    unset _sc_src _sc_dst_dir _sc_name _sc_tmp _sc_target
    return "$_sc_rc"
}

# Collect all user certificates across all Android users (0, work, clones)
collect_user_certs() {
    _cu_dst="$1"
    _cu_count=0
    _cu_ag_best=""
    _cu_ag_best_suf=""

    for _cu_udir in "$USER_CERT_ROOT"/*; do
        [ -d "$_cu_udir/cacerts-added" ] || continue
        for _cu_cert in "$_cu_udir/cacerts-added"/*; do
            [ -f "$_cu_cert" ] && [ ! -L "$_cu_cert" ] || continue
            if is_adguard_intermediate "$_cu_cert"; then
                log "Skipping AdGuard Intermediate CA: ${_cu_cert##*/}"
                continue
            fi
            if is_adguard_personal "$_cu_cert"; then
                _cu_suf="${_cu_cert##*.}"
                case "$_cu_suf" in
                    ''|*[!0-9]*) continue ;;
                esac
                if [ -z "$_cu_ag_best_suf" ] || [ "$_cu_suf" -gt "$_cu_ag_best_suf" ]; then
                    _cu_ag_best_suf="$_cu_suf"
                    _cu_ag_best="$_cu_cert"
                fi
                continue
            fi
            if stage_cert_dedup "$_cu_cert" "$_cu_dst"; then
                _cu_count=$((_cu_count + 1))
                log "Staged user cert: ${_cu_cert##*/} (user ${_cu_udir##*/})"
            else
                log "WARN: Failed to stage user cert: $_cu_cert"
            fi
        done
    done

    if [ -n "$_cu_ag_best" ]; then
        if copy_cert_as_pem "$_cu_ag_best" "$_cu_dst/${ADGUARD_PERSONAL_HASH}.0"; then
            _cu_count=$((_cu_count + 1))
            log "Staged AdGuard Personal CA as ${ADGUARD_PERSONAL_HASH}.0"
        else
            log "WARN: Failed to stage AdGuard Personal CA: $_cu_ag_best"
        fi
    fi

    LAST_USER_CERT_COUNT="$_cu_count"
    unset _cu_dst _cu_count _cu_ag_best _cu_ag_best_suf _cu_udir _cu_cert _cu_suf
    return 0
}

# ── APEX & Namespace Discovery ────────────────────────────────────────────────
# Dynamically list all active Conscrypt APEX cacerts directories (Android 14-17+)
find_apex_conscrypt_dirs() {
    if [ -d "$APEX_CERT_DIR" ]; then
        printf '%s\n' "$APEX_CERT_DIR"
    fi
    for _fa_d in "$APEX_BASE"/com.android.conscrypt@*/cacerts; do
        [ -d "$_fa_d" ] || continue
        printf '%s\n' "$_fa_d"
    done
    unset _fa_d
}

has_apex_conscrypt() {
    [ -d "$APEX_CERT_DIR" ]
}

# Exact mountpoint match on field 5 of /proc/<pid>/mountinfo
is_mounted_at() {
    _im_pid="$1"
    _im_dir="$2"
    _im_mi="$PROC_DIR/$_im_pid/mountinfo"
    [ -r "$_im_mi" ] || { unset _im_pid _im_dir _im_mi; return 1; }
    if [ -n "$CMD_AWK" ]; then
        # shellcheck disable=SC2086
        $CMD_AWK -v d="$_im_dir" '$5 == d { found = 1; exit } END { exit !found }' "$_im_mi" 2>/dev/null
        _im_rc=$?
    else
        grep -q -F -- " $_im_dir " "$_im_mi" 2>/dev/null
        _im_rc=$?
    fi
    unset _im_pid _im_dir _im_mi
    return "$_im_rc"
}

is_tmpfs_mounted_at() {
    _it_pid="$1"
    _it_dir="$2"
    _it_mi="$PROC_DIR/$_it_pid/mountinfo"
    [ -r "$_it_mi" ] || { unset _it_pid _it_dir _it_mi; return 1; }
    if [ -n "$CMD_AWK" ]; then
        # shellcheck disable=SC2086
        $CMD_AWK -v d="$_it_dir" '$5 == d && index($0, " - tmpfs ") { found = 1; exit } END { exit !found }' "$_it_mi" 2>/dev/null
        _it_rc=$?
    else
        grep -F -- " $_it_dir " "$_it_mi" 2>/dev/null | grep -q -F -- " - tmpfs "
        _it_rc=$?
    fi
    unset _it_pid _it_dir _it_mi
    return "$_it_rc"
}

count_mounts_at() {
    _cm_pid="$1"
    _cm_dir="$2"
    _cm_mi="$PROC_DIR/$_cm_pid/mountinfo"
    if [ ! -r "$_cm_mi" ]; then
        printf '0\n'
        unset _cm_pid _cm_dir _cm_mi
        return 0
    fi
    if [ -n "$CMD_AWK" ]; then
        # shellcheck disable=SC2086
        $CMD_AWK -v d="$_cm_dir" '$5 == d { c++ } END { print c + 0 }' "$_cm_mi" 2>/dev/null
    else
        grep -c -F -- " $_cm_dir " "$_cm_mi" 2>/dev/null || printf '0\n'
    fi
    unset _cm_pid _cm_dir _cm_mi
}

# True app zygotes ONLY: PPid == 1, Uid == 0, argv[0] in {zygote, zygote64}.
# Fixes ColorOS/HyperOS where comm is "main" (pgrep misses it) AND pidof zygote64
# falsely returns regular apps (e.g. m.heytap.market with PPid=zygote, Uid!=0).
_zygote_check_dir() {
    _zc_dir="$1"
    [ -r "$_zc_dir/cmdline" ] && [ -r "$_zc_dir/status" ] || return 1
    _zc_cmd=$(tr '\000' '\n' <"$_zc_dir/cmdline" 2>/dev/null | head -n 1 | tr -d ' \r\n')
    case "$_zc_cmd" in
        zygote|zygote64) ;;
        *) return 1 ;;
    esac
    _zc_ppid=""
    _zc_uid=""
    while IFS= read -r _zc_line; do
        case "$_zc_line" in
            PPid:*)
                _zc_ppid=$(printf '%s' "${_zc_line#PPid:}" | tr -d ' \t\r')
                ;;
            Uid:*)
                _zc_uid=$(printf '%s' "${_zc_line#Uid:}" | tr '\t' ' ' | sed 's/^ *//;s/ .*//')
                ;;
        esac
        [ -n "$_zc_ppid" ] && [ -n "$_zc_uid" ] && break
    done <"$_zc_dir/status"
    [ "$_zc_ppid" = "1" ] && [ "$_zc_uid" = "0" ]
}

zygote_pids() {
    _zp_found=0
    if [ "$PROC_DIR" = "/proc" ] && command -v pidof >/dev/null 2>&1; then
        _zp_cands=$(pidof zygote zygote64 2>/dev/null)
        for _zp_p in $_zp_cands; do
            if _zygote_check_dir "$PROC_DIR/$_zp_p"; then
                printf '%s\n' "$_zp_p"
                _zp_found=1
            fi
        done
    fi
    if [ "$_zp_found" -eq 0 ]; then
        for _zp_dir in "$PROC_DIR"/[0-9]*; do
            if _zygote_check_dir "$_zp_dir"; then
                printf '%s\n' "${_zp_dir##*/}"
            fi
        done
    fi
    unset _zp_found _zp_cands _zp_p _zp_dir _zc_dir _zc_cmd _zc_ppid _zc_uid _zc_line
}

# Deduplicate PIDs by /proc/<pid>/ns/mnt inode, preserving input order
ns_unique() {
    _nu_seen=" "
    for _nu_p in "$@"; do
        [ -e "$PROC_DIR/$_nu_p/ns/mnt" ] || continue
        _nu_ino=$(readlink "$PROC_DIR/$_nu_p/ns/mnt" 2>/dev/null)
        [ -n "$_nu_ino" ] || continue
        case "$_nu_seen" in
            *" $_nu_ino "*) continue ;;
            *)
                _nu_seen="$_nu_seen$_nu_ino "
                printf '%s\n' "$_nu_p"
                ;;
        esac
    done
    unset _nu_seen _nu_p _nu_ino
}

# All unique mount namespaces to inject: init (1), true zygotes, and their direct children
ns_target_pids() {
    _nt_z=" $(zygote_pids | tr '\n' ' ') "
    _nt_all="1"
    for _nt_p in $_nt_z; do
        _nt_all="$_nt_all $_nt_p"
    done
    case "$_nt_z" in
        *[0-9]*)
            for _nt_d in "$PROC_DIR"/[0-9]*; do
                [ -r "$_nt_d/stat" ] || continue
                { read -r _nt_s <"$_nt_d/stat"; } 2>/dev/null || continue
                _nt_s="${_nt_s##*) }"
                _nt_s="${_nt_s#* }"
                _nt_ppid="${_nt_s%% *}"
                case "$_nt_z" in
                    *" $_nt_ppid "*) _nt_all="$_nt_all ${_nt_d##*/}" ;;
                esac
            done
            ;;
    esac
    # shellcheck disable=SC2086
    ns_unique $_nt_all
    unset _nt_z _nt_all _nt_p _nt_d _nt_s _nt_ppid
}

# ── SELinux & Permissions ─────────────────────────────────────────────────────
read_selinux_context() {
    _rs_ctx=$(ls -Zd "$1" 2>/dev/null | head -n 1 | sed 's/ .*//')
    case "$_rs_ctx" in
        ''|'?'|*tmpfs*) _rs_ctx="u:object_r:system_security_cacerts_file:s0" ;;
    esac
    printf '%s\n' "$_rs_ctx"
    unset _rs_ctx
}

# Set directory owner/mode/context BEFORE populating files, then set files.
# Prevents tmpfs root inode from staying u:object_r:tmpfs:s0 (Issue #45 / #51 / #55).
apply_dir_attrs() {
    _ad_dir="$1"
    _ad_kind="$2"  # "apex" or "system"
    _ad_ctx="$3"
    if [ "$_ad_kind" = "apex" ]; then
        chown 0:2000 "$_ad_dir" 2>/dev/null || chown 0:0 "$_ad_dir" 2>/dev/null
    else
        chown 0:0 "$_ad_dir" 2>/dev/null
    fi
    chmod 0755 "$_ad_dir" 2>/dev/null || return 1
    if [ "$(getenforce 2>/dev/null)" = "Enforcing" ] && [ -n "$CMD_CHCON" ]; then
        # shellcheck disable=SC2086
        $CMD_CHCON "$_ad_ctx" "$_ad_dir" 2>/dev/null || return 1
    fi
    unset _ad_dir _ad_kind _ad_ctx
    return 0
}

apply_files_attrs() {
    _af_dir="$1"
    _af_kind="$2"
    _af_ctx="$3"
    if [ "$_af_kind" = "apex" ]; then
        chown 1000:1000 "$_af_dir"/* 2>/dev/null || chown 0:0 "$_af_dir"/* 2>/dev/null
    else
        chown 0:0 "$_af_dir"/* 2>/dev/null
    fi
    chmod 0644 "$_af_dir"/* 2>/dev/null
    if [ "$(getenforce 2>/dev/null)" = "Enforcing" ] && [ -n "$CMD_CHCON" ]; then
        # shellcheck disable=SC2086
        $CMD_CHCON "$_af_ctx" "$_af_dir"/* 2>/dev/null || return 1
    fi
    unset _af_dir _af_kind _af_ctx
    return 0
}

# ── Staging & Mounting ────────────────────────────────────────────────────────
refresh_base_snapshot() {
    _rb_src="$SYS_CERT_DIR"
    if has_apex_conscrypt; then
        _rb_src="$APEX_CERT_DIR"
    fi
    if is_tmpfs_mounted_at self "$_rb_src"; then
        if [ "$(count_files "$BASE_CERT_DIR")" -ge "$MIN_CERT_COUNT" ]; then
            unset _rb_src
            return 0
        fi
        # Fallback: /system/etc/security/cacerts may still be unmounted erofs (e.g. MoveCertificate only mounted apex)
        if ! is_tmpfs_mounted_at self "$SYS_CERT_DIR" && [ "$(count_files "$SYS_CERT_DIR")" -ge "$MIN_CERT_COUNT" ]; then
            _rb_src="$SYS_CERT_DIR"
        fi
    fi
    mkdir -p "$BASE_CERT_DIR" 2>/dev/null || { unset _rb_src; return 1; }
    rm -f "$BASE_CERT_DIR"/* 2>/dev/null
    for _rb_f in "$_rb_src"/*; do
        [ -f "$_rb_f" ] && [ ! -L "$_rb_f" ] || continue
        cp -f "$_rb_f" "$BASE_CERT_DIR/" 2>/dev/null || { unset _rb_src _rb_f; return 1; }
    done
    _rb_n=$(count_files "$BASE_CERT_DIR")
    log "Base CA snapshot refreshed: $_rb_n certs from $_rb_src"
    unset _rb_src _rb_f _rb_n
    return 0
}

build_stage() {
    refresh_base_snapshot || return 1
    mkdir -p "$STAGE_DIR" 2>/dev/null || return 1
    rm -f "$STAGE_DIR"/* 2>/dev/null

    for _bs_f in "$BASE_CERT_DIR"/*; do
        [ -f "$_bs_f" ] && [ ! -L "$_bs_f" ] || continue
        cp -f "$_bs_f" "$STAGE_DIR/" 2>/dev/null || { unset _bs_f; return 1; }
    done

    collect_user_certs "$STAGE_DIR"

    _bs_n=$(count_files "$STAGE_DIR")
    if [ "$_bs_n" -lt "$MIN_CERT_COUNT" ]; then
        log "ERROR: Staged cert count too low ($_bs_n < $MIN_CERT_COUNT); aborting"
        unset _bs_f _bs_n
        return 1
    fi
    LAST_STAGE_COUNT="$_bs_n"
    unset _bs_f _bs_n
    return 0
}

mount_tmpfs_safe() {
    _mt_dir="$1"
    # shellcheck disable=SC2086
    if $CMD_MOUNT -t tmpfs -o mode=0755 tmpfs "$_mt_dir" 2>/dev/null; then
        unset _mt_dir
        return 0
    fi
    # shellcheck disable=SC2086
    if ! $CMD_MOUNT -t tmpfs tmpfs "$_mt_dir" 2>/dev/null; then
        unset _mt_dir
        return 1
    fi
    if chmod 0755 "$_mt_dir" 2>/dev/null && [ "$(count_files "$_mt_dir")" -eq 0 ]; then
        unset _mt_dir
        return 0
    fi
    # shellcheck disable=SC2086
    $CMD_UMOUNT "$_mt_dir" 2>/dev/null || $CMD_UMOUNT -l "$_mt_dir" 2>/dev/null
    unset _mt_dir
    return 1
}

unmount_all_local() {
    _ul_dir="$1"
    _ul_i=0
    while is_tmpfs_mounted_at self "$_ul_dir" && [ "$_ul_i" -lt 10 ]; do
        # shellcheck disable=SC2086
        $CMD_UMOUNT "$_ul_dir" 2>/dev/null || $CMD_UMOUNT -l "$_ul_dir" 2>/dev/null || break
        _ul_i=$((_ul_i + 1))
    done
    unset _ul_dir _ul_i
}

unmount_dir_in_ns() {
    _un_pid="$1"
    _un_dir="$2"
    [ -n "$CMD_NSENTER" ] || return 0
    [ -e "$PROC_DIR/$_un_pid/ns/mnt" ] || return 0
    _un_i=0
    while is_tmpfs_mounted_at "$_un_pid" "$_un_dir" && [ "$_un_i" -lt 8 ]; do
        # shellcheck disable=SC2086
        $CMD_NSENTER --mount="$PROC_DIR/$_un_pid/ns/mnt" -- $CMD_UMOUNT "$_un_dir" 2>/dev/null || \
            $CMD_NSENTER --mount="$PROC_DIR/$_un_pid/ns/mnt" -- $CMD_UMOUNT -l "$_un_dir" 2>/dev/null || break
        _un_i=$((_un_i + 1))
    done
    unset _un_pid _un_dir _un_i
}

trim_stacked_mounts_in_ns() {
    _ts_pid="$1"
    _ts_dir="$2"
    [ -n "$CMD_NSENTER" ] || return 0
    _ts_i=0
    while [ "$(count_mounts_at "$_ts_pid" "$_ts_dir")" -gt 1 ] && [ "$_ts_i" -lt 8 ]; do
        # shellcheck disable=SC2086
        $CMD_NSENTER --mount="$PROC_DIR/$_ts_pid/ns/mnt" -- $CMD_UMOUNT "$_ts_dir" 2>/dev/null || break
        _ts_i=$((_ts_i + 1))
    done
    unset _ts_pid _ts_dir _ts_i
}

release_temp_mount() {
    if [ -n "$CMD_NSENTER" ]; then
        for _rt_p in 1 $(zygote_pids); do
            unmount_dir_in_ns "$_rt_p" "$TEMP_MOUNT"
        done
    fi
    unmount_all_local "$TEMP_MOUNT"
    if ! is_mounted_at self "$TEMP_MOUNT"; then
        rmdir "$TEMP_MOUNT" 2>/dev/null
    fi
    unset _rt_p
}

write_stats() {
    mkdir -p "$DATA_DIR" 2>/dev/null
    _ws_tmp="$STATS_FILE.tmp.$$"
    {
        for _ws_kv in "$@"; do
            printf '%s\n' "$_ws_kv"
        done
    } >"$_ws_tmp" 2>/dev/null && mv -f "$_ws_tmp" "$STATS_FILE" 2>/dev/null
    rm -f "$_ws_tmp" 2>/dev/null
    unset _ws_tmp _ws_kv
}

# Bind active Conscrypt APEX dirs inside a single PID's mount namespace.
# Args: <pid> <primary_src> <fallback_src> <probe_filename> <apex_dirs_space_sep>
_bind_apex_in_ns() {
    _ba_pid="$1"
    _ba_src="$2"
    _ba_alt="$3"
    _ba_probe="$4"
    _ba_dirs="$5"
    [ -n "$CMD_NSENTER" ] || { unset _ba_pid _ba_src _ba_alt _ba_probe _ba_dirs; return 1; }
    [ -e "$PROC_DIR/$_ba_pid/ns/mnt" ] || { unset _ba_pid _ba_src _ba_alt _ba_probe _ba_dirs; return 1; }
    # shellcheck disable=SC2086
    $CMD_NSENTER --mount="$PROC_DIR/$_ba_pid/ns/mnt" -- /system/bin/sh -c '
        src="$1"; alt="$2"; probe="$3"; shift 3
        if [ -n "$probe" ] && [ ! -f "$src/$probe" ]; then
            [ -f "$alt/$probe" ] && src="$alt" || exit 1
        fi
        for d in "$@"; do
            [ -d "$d" ] || continue
            i=0
            while [ "$i" -lt 8 ] && grep -q " $d " /proc/self/mountinfo 2>/dev/null; do
                grep " $d " /proc/self/mountinfo 2>/dev/null | grep -q " - tmpfs " || break
                /system/bin/umount "$d" 2>/dev/null || umount "$d" 2>/dev/null || /system/bin/umount -l "$d" 2>/dev/null || umount -l "$d" 2>/dev/null || break
                i=$((i + 1))
            done
            /system/bin/mount --bind "$src" "$d" 2>/dev/null || mount --bind "$src" "$d" 2>/dev/null || exit 1
        done
        exit 0
    ' atuc "$_ba_src" "$_ba_alt" "$_ba_probe" $_ba_dirs 2>/dev/null
    _ba_rc=$?
    unset _ba_pid _ba_src _ba_alt _ba_probe _ba_dirs
    return "$_ba_rc"
}

# Inject unified tmpfs store into /system/etc/security/cacerts AND (if present)
# /apex/com.android.conscrypt[/ @ver]/cacerts across init, zygotes, and children.
inject_certs() {
    lock_acquire "$LOCK_DIR/inject.lock" 20 || {
        log "WARN: inject lock busy, skipping"
        return 1
    }

    if ! build_stage; then
        lock_release "$LOCK_DIR/inject.lock"
        return 1
    fi

    _ic_ctx=$(read_selinux_context "$SYS_CERT_DIR")
    _ic_kind="system"
    if has_apex_conscrypt; then
        _ic_ctx=$(read_selinux_context "$APEX_CERT_DIR")
        _ic_kind="apex"
    fi

    release_temp_mount
    mkdir -p "$TEMP_MOUNT" 2>/dev/null || {
        log "ERROR: Cannot create $TEMP_MOUNT"
        lock_release "$LOCK_DIR/inject.lock"
        return 1
    }
    if ! mount_tmpfs_safe "$TEMP_MOUNT"; then
        log "ERROR: Failed to mount tmpfs at $TEMP_MOUNT"
        lock_release "$LOCK_DIR/inject.lock"
        return 1
    fi

    # Relabel mountpoint directory BEFORE copying files
    if ! apply_dir_attrs "$TEMP_MOUNT" "$_ic_kind" "$_ic_ctx"; then
        log "ERROR: Failed to apply directory attrs/SELinux context on $TEMP_MOUNT"
        release_temp_mount
        lock_release "$LOCK_DIR/inject.lock"
        return 1
    fi

    if ! cp -f "$STAGE_DIR"/* "$TEMP_MOUNT/" 2>/dev/null; then
        for _ic_f in "$STAGE_DIR"/*; do
            [ -f "$_ic_f" ] || continue
            if ! cp -f "$_ic_f" "$TEMP_MOUNT/"; then
                log "ERROR: Failed to copy ${_ic_f##*/} into $TEMP_MOUNT"
                release_temp_mount
                lock_release "$LOCK_DIR/inject.lock"
                return 1
            fi
        done
    fi

    if ! apply_files_attrs "$TEMP_MOUNT" "$_ic_kind" "$_ic_ctx"; then
        log "ERROR: Failed to apply file attrs/SELinux context on $TEMP_MOUNT"
        release_temp_mount
        lock_release "$LOCK_DIR/inject.lock"
        return 1
    fi

    # Verify SELinux context is not left as tmpfs:s0 under Enforcing
    if [ "$(getenforce 2>/dev/null)" = "Enforcing" ]; then
        _ic_chk=$(ls -Zd "$TEMP_MOUNT" 2>/dev/null)
        case "$_ic_chk" in
            *tmpfs*)
                log "ERROR: $TEMP_MOUNT still has tmpfs SELinux context: $_ic_chk"
                release_temp_mount
                lock_release "$LOCK_DIR/inject.lock"
                return 1
                ;;
        esac
    fi

    # 1. Bind onto /system/etc/security/cacerts (ensures Flutter/BoringSSL & legacy apps see certs)
    unmount_all_local "$SYS_CERT_DIR"
    # shellcheck disable=SC2086
    if $CMD_MOUNT --bind "$TEMP_MOUNT" "$SYS_CERT_DIR" 2>/dev/null; then
        log "Bound $SYS_CERT_DIR (ctx=$_ic_ctx)"
    else
        log "WARN: Failed to bind $SYS_CERT_DIR"
    fi

    # 2. If Conscrypt APEX exists (Android 14-17+), bind onto active APEX paths & all namespaces
    _ic_ns_ok=0
    _ic_ns_fail=0
    _ic_sweep_ok=0
    if has_apex_conscrypt; then
        _ic_apex_dirs=$(find_apex_conscrypt_dirs)
        _ic_probe=""
        for _ic_pf in "$TEMP_MOUNT"/*; do
            [ -f "$_ic_pf" ] && { _ic_probe="${_ic_pf##*/}"; break; }
        done

        # 2a. Immediately bind in current (root) namespace before scanning child PIDs
        for _ic_ad in $_ic_apex_dirs; do
            unmount_all_local "$_ic_ad"
            # shellcheck disable=SC2086
            if $CMD_MOUNT --bind "$TEMP_MOUNT" "$_ic_ad" 2>/dev/null; then
                log "Bound $_ic_ad"
            else
                log "WARN: Failed to bind $_ic_ad in root ns"
            fi
        done

        if [ -n "$CMD_NSENTER" ]; then
            _ic_self_ns=$(readlink "$PROC_DIR/self/ns/mnt" 2>/dev/null)
            _ic_done_ns=" "
            [ -n "$_ic_self_ns" ] && _ic_done_ns=" $_ic_self_ns "

            # 2b. Bind init (1) and true zygotes FIRST so all future app forks inherit /apex
            # shellcheck disable=SC2046
            _ic_core_pids=$(ns_unique 1 $(zygote_pids))
            for _ic_p in $_ic_core_pids; do
                _ic_p_ns=$(readlink "$PROC_DIR/$_ic_p/ns/mnt" 2>/dev/null)
                case "$_ic_done_ns" in
                    *" $_ic_p_ns "*)
                        _ic_ns_ok=$((_ic_ns_ok + 1))
                        continue
                        ;;
                esac
                if _bind_apex_in_ns "$_ic_p" "$TEMP_MOUNT" "$SYS_CERT_DIR" "$_ic_probe" "$_ic_apex_dirs"; then
                    _ic_ns_ok=$((_ic_ns_ok + 1))
                    [ -n "$_ic_p_ns" ] && _ic_done_ns="$_ic_done_ns$_ic_p_ns "
                else
                    _ic_ns_fail=$((_ic_ns_fail + 1))
                fi
            done

            # 2c. Pass 1: bind all currently running child namespaces
            _ic_pids=$(ns_target_pids)
            for _ic_p in $_ic_pids; do
                _ic_p_ns=$(readlink "$PROC_DIR/$_ic_p/ns/mnt" 2>/dev/null)
                case "$_ic_done_ns" in
                    *" $_ic_p_ns "*) continue ;;
                esac
                if _bind_apex_in_ns "$_ic_p" "$TEMP_MOUNT" "$SYS_CERT_DIR" "$_ic_probe" "$_ic_apex_dirs"; then
                    _ic_ns_ok=$((_ic_ns_ok + 1))
                    [ -n "$_ic_p_ns" ] && _ic_done_ns="$_ic_done_ns$_ic_p_ns "
                else
                    _ic_ns_fail=$((_ic_ns_fail + 1))
                fi
            done

            # 2d. Pass 2 (catch-up sweep): catch any app forked during 2a-2b before zygote was bound
            _ic_sweep_pids=$(ns_target_pids)
            for _ic_p in $_ic_sweep_pids; do
                is_tmpfs_mounted_at "$_ic_p" "$APEX_CERT_DIR" && continue
                if _bind_apex_in_ns "$_ic_p" "$TEMP_MOUNT" "$SYS_CERT_DIR" "$_ic_probe" "$_ic_apex_dirs"; then
                    _ic_ns_ok=$((_ic_ns_ok + 1))
                    _ic_sweep_ok=$((_ic_sweep_ok + 1))
                else
                    _ic_ns_fail=$((_ic_ns_fail + 1))
                fi
            done
            log "Namespace inject complete: ok=$_ic_ns_ok fail=$_ic_ns_fail sweep=$_ic_sweep_ok"
        else
            log "WARN: nsenter unavailable; skipping namespace injection"
        fi

        if [ "$SDK" -ge 37 ]; then
            log "INFO: Android 17+ (SDK $SDK) enforces Certificate Transparency for targetSdk>=37 apps; MitM proxies must embed SCTs and inject CT log lists."
        fi
    fi

    release_temp_mount

    _ic_sys_n=$(count_files "$SYS_CERT_DIR")
    _ic_apex_n=0
    has_apex_conscrypt && _ic_apex_n=$(count_files "$APEX_CERT_DIR")
    write_stats \
        "SDK=$SDK" \
        "SYS_CERTS=$_ic_sys_n" \
        "APEX_CERTS=$_ic_apex_n" \
        "USER_CERTS=${LAST_USER_CERT_COUNT:-0}" \
        "NS_OK=$_ic_ns_ok" \
        "NS_FAIL=$_ic_ns_fail" \
        "LAST_INJECT=$(date +%s 2>/dev/null || printf '0')"

    log "Inject finished: sys=$_ic_sys_n apex=$_ic_apex_n user=${LAST_USER_CERT_COUNT:-0}"
    lock_release "$LOCK_DIR/inject.lock"
    unset _ic_ctx _ic_kind _ic_f _ic_chk _ic_ns_ok _ic_ns_fail _ic_sweep_ok _ic_apex_dirs _ic_core_pids _ic_pids _ic_sweep_pids _ic_probe _ic_pf _ic_ad _ic_p _ic_p_ns _ic_self_ns _ic_done_ns _ic_sys_n _ic_apex_n
    return 0
}

# Heal any existing target namespace missing the live /apex tmpfs mount (no full remount)
reconcile_missing_apex_mounts() {
    has_apex_conscrypt || return 0
    [ -n "$CMD_NSENTER" ] || return 0
    is_tmpfs_mounted_at self "$SYS_CERT_DIR" || return 0

    _rm_dirs=$(find_apex_conscrypt_dirs)
    _rm_probe=""
    for _rm_pf in "$SYS_CERT_DIR"/*; do
        [ -f "$_rm_pf" ] && { _rm_probe="${_rm_pf##*/}"; break; }
    done
    _rm_healed=0
    _rm_pids=$(ns_target_pids)
    for _rm_p in $_rm_pids; do
        is_tmpfs_mounted_at "$_rm_p" "$APEX_CERT_DIR" && continue
        if _bind_apex_in_ns "$_rm_p" "$SYS_CERT_DIR" "$APEX_CERT_DIR" "$_rm_probe" "$_rm_dirs"; then
            _rm_healed=$((_rm_healed + 1))
        fi
    done
    if [ "$_rm_healed" -gt 0 ]; then
        log "Reconciled $_rm_healed namespace(s) missing Conscrypt APEX mount"
    fi
    unset _rm_dirs _rm_probe _rm_pf _rm_healed _rm_pids _rm_p
    return 0
}

# Refresh already-mounted tmpfs in place (for live sync on user cert add/remove)
sync_live_store() {
    _sl_target="$SYS_CERT_DIR"
    if has_apex_conscrypt; then
        _sl_target="$APEX_CERT_DIR"
    fi
    if ! is_tmpfs_mounted_at self "$_sl_target"; then
        inject_certs
        return $?
    fi

    lock_acquire "$LOCK_DIR/inject.lock" 20 || return 1
    if ! build_stage; then
        lock_release "$LOCK_DIR/inject.lock"
        return 1
    fi

    _sl_ctx=$(read_selinux_context "$_sl_target")
    _sl_kind="system"
    has_apex_conscrypt && _sl_kind="apex"

    # Add/update staged certs
    for _sl_f in "$STAGE_DIR"/*; do
        [ -f "$_sl_f" ] || continue
        _sl_name="${_sl_f##*/}"
        if [ ! -f "$_sl_target/$_sl_name" ] || ! cmp -s "$_sl_f" "$_sl_target/$_sl_name" 2>/dev/null; then
            cp -f "$_sl_f" "$_sl_target/$_sl_name" 2>/dev/null
        fi
    done

    # Remove deleted user certs
    for _sl_f in "$_sl_target"/*; do
        [ -f "$_sl_f" ] || continue
        _sl_name="${_sl_f##*/}"
        [ -f "$STAGE_DIR/$_sl_name" ] || rm -f "$_sl_f" 2>/dev/null
    done

    apply_files_attrs "$_sl_target" "$_sl_kind" "$_sl_ctx"
    _sl_sys_n=$(count_files "$SYS_CERT_DIR")
    _sl_apex_n=0
    has_apex_conscrypt && _sl_apex_n=$(count_files "$APEX_CERT_DIR")
    write_stats \
        "SDK=$SDK" \
        "SYS_CERTS=$_sl_sys_n" \
        "APEX_CERTS=$_sl_apex_n" \
        "USER_CERTS=${LAST_USER_CERT_COUNT:-0}" \
        "LAST_INJECT=$(date +%s 2>/dev/null || printf '0')"
    log "Live sync updated $_sl_target (total=$_sl_sys_n, user=${LAST_USER_CERT_COUNT:-0})"
    lock_release "$LOCK_DIR/inject.lock"
    reconcile_missing_apex_mounts
    unset _sl_target _sl_ctx _sl_kind _sl_f _sl_name _sl_sys_n _sl_apex_n
    return 0
}

# Ensure any newly restarted zygote has the APEX overlay (Issue #46 / zygote crash)
reconcile_zygote_mounts() {
    has_apex_conscrypt || return 0
    [ -n "$CMD_NSENTER" ] || return 0
    is_tmpfs_mounted_at self "$SYS_CERT_DIR" || return 0

    _rz_dirs=$(find_apex_conscrypt_dirs)
    _rz_zps=$(zygote_pids)
    _rz_missing=0
    for _rz_z in $_rz_zps; do
        for _rz_d in $_rz_dirs; do
            if ! is_tmpfs_mounted_at "$_rz_z" "$_rz_d"; then
                _rz_missing=1
                break
            fi
        done
        [ "$_rz_missing" -eq 1 ] && break
    done
    if [ "$_rz_missing" -eq 1 ]; then
        log "Detected zygote missing Conscrypt mount; re-injecting"
        inject_certs
    fi
    unset _rz_dirs _rz_zps _rz_missing _rz_z _rz_d
    return 0
}
