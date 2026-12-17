#!/bin/sh
# Unit test suite for AlwaysTrustUserCerts (runs on Linux sh/dash/bash and Android mksh)

set -u

SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)"
REPO_DIR="$(CDPATH='' cd -- "$SCRIPT_DIR/.." && pwd)"

PASS=0
FAIL=0

pass() {
    PASS=$((PASS + 1))
    printf '  [PASS] %s\n' "$1"
}

fail() {
    FAIL=$((FAIL + 1))
    printf '  [FAIL] %s\n' "$1" >&2
}

assert_eq() {
    _actual="$1"
    _expected="$2"
    _msg="$3"
    if [ "$_actual" = "$_expected" ]; then
        pass "$_msg"
    else
        fail "$_msg (expected='$_expected', actual='$_actual')"
    fi
}

assert_true() {
    _msg="$1"
    shift
    if "$@"; then
        pass "$_msg"
    else
        fail "$_msg"
    fi
}

# ---------------------------------------------------------------------------
# 1. Shell syntax & LF line-ending checks
# ---------------------------------------------------------------------------
printf '==> Syntax and line-ending checks\n'
for f in \
    "$REPO_DIR/sh/common.sh" \
    "$REPO_DIR/post-fs-data.sh" \
    "$REPO_DIR/service.sh" \
    "$REPO_DIR/customize.sh" \
    "$REPO_DIR/action.sh" \
    "$REPO_DIR/uninstall.sh" \
    "$REPO_DIR/META-INF/com/google/android/update-binary"; do
    if sh -n "$f"; then
        pass "sh -n $(basename "$f")"
    else
        fail "sh -n $(basename "$f")"
    fi
    if awk '/\r$/ { found=1; exit 0 } END { exit !found }' "$f"; then
        fail "LF line endings: $(basename "$f") contains CR"
    else
        pass "LF line endings: $(basename "$f")"
    fi
done

# ---------------------------------------------------------------------------
# 2. Load sh/common.sh in isolated sandbox
# ---------------------------------------------------------------------------
TMP_ROOT="$(mktemp -d 2>/dev/null || echo "/tmp/atuc_unit_$$")"
mkdir -p "$TMP_ROOT"
cleanup() {
    rm -rf "$TMP_ROOT"
}
trap cleanup EXIT INT TERM

ATUC_DATA_DIR="$TMP_ROOT/state"
export ATUC_DATA_DIR
mkdir -p "$ATUC_DATA_DIR"

# shellcheck source=sh/common.sh
. "$REPO_DIR/sh/common.sh"

# ---------------------------------------------------------------------------
# 3. count_files
# ---------------------------------------------------------------------------
printf '==> count_files\n'
mkdir -p "$TMP_ROOT/empty_dir" "$TMP_ROOT/files_dir/subdir"
: > "$TMP_ROOT/files_dir/a.0"
: > "$TMP_ROOT/files_dir/b.0"
assert_eq "$(count_files "$TMP_ROOT/nonexistent")" "0" "count_files on missing dir"
assert_eq "$(count_files "$TMP_ROOT/empty_dir")" "0" "count_files on empty dir"
assert_eq "$(count_files "$TMP_ROOT/files_dir")" "2" "count_files counts regular files only"

# ---------------------------------------------------------------------------
# 4. encode_base64_64 & copy_cert_as_pem (PEM pass-through + DER->PEM)
# ---------------------------------------------------------------------------
printf '==> DER/PEM conversion (no fold dependency)\n'
PEM_SRC="$TMP_ROOT/test_pem.0"
PEM_DST="$TMP_ROOT/out_pem.0"
cat <<'EOF' > "$PEM_SRC"
-----BEGIN CERTIFICATE-----
MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEA
-----END CERTIFICATE-----
EOF
assert_true "copy_cert_as_pem on PEM input" copy_cert_as_pem "$PEM_SRC" "$PEM_DST"
if cmp -s "$PEM_SRC" "$PEM_DST"; then
    pass "PEM pass-through preserves content"
else
    fail "PEM pass-through altered content"
fi

# Create a 120-byte synthetic DER file (starts with 0x30 0x82, triggers multi-line base64 wrap)
DER_SRC="$TMP_ROOT/test_der.0"
DER_DST="$TMP_ROOT/out_der.0"
printf '\060\202\000\164' > "$DER_SRC"
i=0
while [ "$i" -lt 29 ]; do
    printf 'ABCD' >> "$DER_SRC"
    i=$((i + 1))
done
assert_true "copy_cert_as_pem on DER input" copy_cert_as_pem "$DER_SRC" "$DER_DST"
FIRST_LINE="$(sed -n '1p' "$DER_DST")"
LAST_LINE="$(tail -n 1 "$DER_DST")"
assert_eq "$FIRST_LINE" "-----BEGIN CERTIFICATE-----" "DER->PEM header"
assert_eq "$LAST_LINE" "-----END CERTIFICATE-----" "DER->PEM footer"
# Every base64 body line must be <= 64 chars
MAX_LEN="$(awk '!/^-----/ { if (length($0) > m) m = length($0) } END { print m + 0 }' "$DER_DST")"
if [ "$MAX_LEN" -gt 0 ] && [ "$MAX_LEN" -le 64 ]; then
    pass "DER->PEM body wrapped to <= 64 chars (max=$MAX_LEN)"
else
    fail "DER->PEM body line length invalid (max=$MAX_LEN)"
fi

# ---------------------------------------------------------------------------
# 5. stage_cert_dedup (identical dedup + hash collision renaming)
# ---------------------------------------------------------------------------
printf '==> stage_cert_dedup\n'
STAGE="$TMP_ROOT/stage"
mkdir -p "$STAGE"
CERT_A="$TMP_ROOT/ca_a.0"
CERT_B="$TMP_ROOT/ca_b.0"
cat <<'EOF' > "$CERT_A"
-----BEGIN CERTIFICATE-----
AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
-----END CERTIFICATE-----
EOF
cat <<'EOF' > "$CERT_B"
-----BEGIN CERTIFICATE-----
BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
-----END CERTIFICATE-----
EOF
assert_true "stage first cert 12345678.0" stage_cert_dedup "$CERT_A" "$STAGE" "12345678.0"
assert_true "stage identical cert 12345678.0 (dedup)" stage_cert_dedup "$CERT_A" "$STAGE" "12345678.0"
assert_eq "$(count_files "$STAGE")" "1" "identical cert deduplicated"
assert_true "stage colliding cert 12345678.0 -> .1" stage_cert_dedup "$CERT_B" "$STAGE" "12345678.0"
assert_eq "$(count_files "$STAGE")" "2" "colliding cert saved with incremented suffix"
if [ -f "$STAGE/12345678.1" ]; then
    pass "colliding cert named 12345678.1"
else
    fail "expected 12345678.1 to exist"
fi

# ---------------------------------------------------------------------------
# 6. Bootloop 3-strike guard
# ---------------------------------------------------------------------------
printf '==> Bootloop 3-strike guard\n'
guard_reset
assert_eq "$(read_fail_count)" "0" "fail_count starts at 0"
if guard_is_blocked; then fail "guard should not block at 0"; else pass "guard allows at 0"; fi
write_fail_count 2
if guard_is_blocked; then fail "guard should not block at 2"; else pass "guard allows at 2"; fi
write_fail_count 3
if guard_is_blocked; then pass "guard blocks at 3"; else fail "guard should block at 3"; fi
guard_reset
assert_eq "$(read_fail_count)" "0" "guard_reset resets to 0"

# ---------------------------------------------------------------------------
# 7. Lock acquire / release & stale lock recovery
# ---------------------------------------------------------------------------
printf '==> Lock acquire/release\n'
TEST_LOCK="$LOCK_DIR/unit.lock"
assert_true "lock_acquire succeeds" lock_acquire "$TEST_LOCK" 2
if [ -d "$TEST_LOCK" ]; then
    pass "lock directory created"
else
    fail "lock directory missing"
fi
lock_release "$TEST_LOCK"
if [ ! -d "$TEST_LOCK" ]; then
    pass "lock_release removes lock directory"
else
    fail "lock_release left lock directory"
fi
# Stale lock with dead PID 999999
mkdir -p "$TEST_LOCK"
echo "999999" > "$TEST_LOCK/pid"
assert_true "lock_acquire recovers stale lock" lock_acquire "$TEST_LOCK" 2
lock_release "$TEST_LOCK"

# ---------------------------------------------------------------------------
# 8. service.sh build_inotify_args (detects newly created cacerts-added)
# ---------------------------------------------------------------------------
printf '==> build_inotify_args (dynamic watch list)\n'
ATUC_LIB_ONLY=1
MODDIR="$REPO_DIR"
export ATUC_LIB_ONLY MODDIR
# shellcheck source=service.sh
. "$REPO_DIR/service.sh"
MOCK_USER_ROOT="$TMP_ROOT/user_root"
mkdir -p "$MOCK_USER_ROOT/0"
USER_CERT_ROOT="$MOCK_USER_ROOT"
ARGS_BEFORE="$(build_inotify_args)"
assert_eq "$ARGS_BEFORE" " $MOCK_USER_ROOT/0:nydm" "watches user dir before cacerts-added exists"
mkdir -p "$MOCK_USER_ROOT/0/cacerts-added"
ARGS_AFTER="$(build_inotify_args)"
assert_eq "$ARGS_AFTER" " $MOCK_USER_ROOT/0:nydm $MOCK_USER_ROOT/0/cacerts-added:nwdmyDM" "watch list updates when cacerts-added is created"

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
printf '\nResults: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
