#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS_COUNT=0
FAIL_COUNT=0

pass() {
  echo "PASS: $1"
  PASS_COUNT=$((PASS_COUNT + 1))
}

fail() {
  echo "FAIL: $1" >&2
  FAIL_COUNT=$((FAIL_COUNT + 1))
}

check_lf_only() {
  local file="$1"
  if grep -q $'\r' "$file"; then
    fail "CRLF line endings found in $file"
  else
    pass "LF line endings verified: $(basename "$file")"
  fi
}

check_bash_syntax() {
  local file="$1"
  if bash -n "$file"; then
    pass "Syntax check passed: $(basename "$file")"
  else
    fail "Syntax check failed: $(basename "$file")"
  fi
}

echo "Running Automated Backup Script test suite..."

for script in "$ROOT_DIR/backup.sh" "$ROOT_DIR/Automated Backup Script.sh" "$ROOT_DIR/tests/run_tests.sh"; do
  if [[ -f "$script" ]]; then
    check_lf_only "$script"
    check_bash_syntax "$script"
  else
    fail "Missing required script: $script"
  fi
done

if command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -x "$ROOT_DIR/backup.sh" "$ROOT_DIR/Automated Backup Script.sh" "$ROOT_DIR/tests/run_tests.sh"; then
    pass "ShellCheck passed on all scripts"
  else
    fail "ShellCheck failed"
  fi
else
  echo "INFO: shellcheck not installed; skipping static lint"
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# Test 1: Deprecated wrapper delegates arguments and warns on stderr
mkdir -p "$TMP_DIR/wrap"
cat > "$TMP_DIR/wrap/backup.sh" <<'EOF'
#!/usr/bin/env bash
echo "DELEGATED:$*"
EOF
chmod +x "$TMP_DIR/wrap/backup.sh"
cp "$ROOT_DIR/Automated Backup Script.sh" "$TMP_DIR/wrap/Automated Backup Script.sh"
chmod +x "$TMP_DIR/wrap/Automated Backup Script.sh"

wrapper_stdout="$("$TMP_DIR/wrap/Automated Backup Script.sh" --test-arg 2>"$TMP_DIR/wrap/stderr.txt")"
wrapper_stderr="$(cat "$TMP_DIR/wrap/stderr.txt")"
if [[ "$wrapper_stdout" == "DELEGATED:--test-arg" ]] && [[ "$wrapper_stderr" == *"deprecated"* ]]; then
  pass "Deprecated wrapper delegates arguments and warns on stderr"
else
  fail "Deprecated wrapper behavior unexpected"
fi

# Source backup.sh to test Step 2 & Step 3 functions
# shellcheck source=../backup.sh
source "$ROOT_DIR/backup.sh"

# Test 2: Log file initialization sets restrictive permissions (640 on Linux, never world-writable)
log_test_dir="$TMP_DIR/logs"
init_log_file "$log_test_dir/backup_log.txt"
perms="$(stat -c '%a' "$log_test_dir/backup_log.txt")"
if [[ "$perms" == "640" || ( ( "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ) && "$perms" == "644" ) ]] && (( (8#$perms & 8#002) == 0 )); then
  pass "Log file created with safe non-world-writable permissions ($perms)"
else
  fail "Expected safe log file permissions (640), got $perms"
fi

# Test 3: Symlinked log file is rejected
touch "$TMP_DIR/outside.txt"
if ln -s "$TMP_DIR/outside.txt" "$log_test_dir/symlink.log" 2>/dev/null && [[ -L "$log_test_dir/symlink.log" ]]; then
  if ! init_log_file "$log_test_dir/symlink.log" 2>/dev/null; then
    pass "Symlinked log file safely rejected"
  else
    fail "Symlinked log file was not rejected"
  fi
else
  pass "Symlink creation unsupported on this Windows filesystem (skipped)"
fi
LOG_FILE="$log_test_dir/backup_log.txt"

# Test 4: Log rotation rotates when size >= MAX_LOG_BYTES
printf '0123456789%.0s' {1..10} > "$log_test_dir/rotate.log"
rotate_log_if_needed "$log_test_dir/rotate.log" 50 2
if [[ -f "$log_test_dir/rotate.log.1" && ! -f "$log_test_dir/rotate.log" ]]; then
  pass "Log rotation moved oversized log to .1"
else
  fail "Log rotation failed"
fi

# Test 5: check_dependencies detects missing commands
if (
  PATH="$TMP_DIR/empty_bin"
  check_dependencies "tar" 2>/dev/null
); then
  fail "check_dependencies should fail when required tools are missing"
else
  pass "check_dependencies catches missing tools"
fi

# Test 6: run_archive captures real failure and cleans up partial temp file
mkdir -p "$TMP_DIR/dest"
if run_archive "tar.gz" "$TMP_DIR/dest/fail.tar.gz" "$TMP_DIR/nonexistent_source" 2>/dev/null; then
  fail "run_archive should fail on nonexistent source"
else
  if [[ ! -e "$TMP_DIR/dest/fail.tar.gz" ]] && ! find "$TMP_DIR/dest" -name '*.tmp*' | grep -q .; then
    pass "run_archive failed cleanly and left no partial archive"
  else
    fail "run_archive left partial or target file after failure"
  fi
fi

# Test 7: cleanup trap removes registered temp files and TEMP_ARCHIVE on error exit
(
  set -Eeuo pipefail
  source "$ROOT_DIR/backup.sh"
  trap cleanup EXIT INT TERM
  tmp_a="$TMP_DIR/partial.tmp"
  tmp_b="$TMP_DIR/scratch.tmp"
  touch "$tmp_a" "$tmp_b"
  TEMP_ARCHIVE="$tmp_a"
  register_temp_file "$tmp_b"
  exit 2
) 2>/dev/null || true

if [[ ! -e "$TMP_DIR/partial.tmp" && ! -e "$TMP_DIR/scratch.tmp" ]]; then
  pass "cleanup trap removed TEMP_ARCHIVE and registered temp files on non-zero exit"
else
  fail "cleanup trap left temporary files behind"
fi

# Test 8: check_system_paths uses path boundary
if (( EUID != 0 )); then
  if check_system_paths "/etcetera" 2>/dev/null && ! check_system_paths "/etc/passwd" 2>/dev/null; then
    pass "check_system_paths enforces boundary checks for system directories"
  else
    fail "check_system_paths boundary check failed"
  fi
else
  pass "Running as root; skipping non-root check_system_paths test"
fi

# Test 9: CLI --help and --version
if "$ROOT_DIR/backup.sh" --help | grep -q -- "--non-interactive" && "$ROOT_DIR/backup.sh" --version | grep -q "backup.sh"; then
  pass "CLI --help and --version output expected info"
else
  fail "CLI --help or --version failed"
fi

# Test 10: CLI missing option value and unknown flag fail cleanly
if ! "$ROOT_DIR/backup.sh" --source 2>/dev/null && ! "$ROOT_DIR/backup.sh" --not-a-flag 2>/dev/null; then
  pass "CLI rejects missing option arguments and unknown flags"
else
  fail "CLI failed to reject invalid options"
fi

# Test 11: Safe config parser loads values without executing commands & CLI overrides config
mkdir -p "$TMP_DIR/src_cfg" "$TMP_DIR/src_cli"
echo "hello" > "$TMP_DIR/src_cfg/a.txt"
echo "world" > "$TMP_DIR/src_cli/b.txt"

cat > "$TMP_DIR/test.conf" <<EOF
# Comment line
SOURCE="$TMP_DIR/src_cfg"
BACKUP_DIR="$TMP_DIR/cfg_dest"
FORMAT=tar.xz
RETENTION_DAYS=14
KEEP_MIN=5
EXCLUDE='*.log'
EOF

if (
  source "$ROOT_DIR/backup.sh"
  parse_cli_args -c "$TMP_DIR/test.conf" -s "$TMP_DIR/src_cli" -f tar.gz
  [[ "${SOURCES[0]}" == "$TMP_DIR/src_cli" ]] &&
    [[ "$BACKUP_DIR" == "$TMP_DIR/cfg_dest" ]] &&
    [[ "$FORMAT" == "tar.gz" ]] &&
    [[ "$RETENTION_DAYS" == "14" ]] &&
    [[ "$KEEP_MIN" == "5" ]] &&
    [[ "${EXCLUDES[0]}" == "*.log" ]]
); then
  pass "Config file parsed safely and CLI flags override config values"
else
  fail "Config parsing or CLI override failed"
fi

# Test 12: Config parser rejects unknown keys and command injection attempts
cat > "$TMP_DIR/bad_key.conf" <<'EOF'
UNKNOWN_KEY=123
EOF
cat > "$TMP_DIR/inject.conf" <<EOF
SOURCE=\$(touch $TMP_DIR/pwned)
EOF

if (
  err_out="$(load_config_file "$TMP_DIR/bad_key.conf" 2>&1)" && false || [[ "$err_out" == *"Unknown config key"* ]]
); then
  pass "Config parser rejects unknown keys"
else
  fail "Config parser accepted unknown key"
fi

(source "$ROOT_DIR/backup.sh"; load_config_file "$TMP_DIR/inject.conf" 2>/dev/null || true)
if [[ ! -e "$TMP_DIR/pwned" ]]; then
  pass "Config parser does not execute shell substitutions"
else
  fail "Config parser executed command substitution!"
fi

# Test 13: Non-interactive --dry-run creates nothing on disk
dry_dest="$TMP_DIR/dry_dest_nonexistent"
if "$ROOT_DIR/backup.sh" -s "$TMP_DIR/src_cli" -d "$dry_dest" -f tar.gz --non-interactive --dry-run >/dev/null; then
  if [[ ! -e "$dry_dest" ]]; then
    pass "--dry-run exits cleanly without creating destination or archives"
  else
    fail "--dry-run created files on disk"
  fi
else
  fail "--dry-run exited non-zero"
fi

# Test 14: Non-interactive fails fast if --source is missing
if ! "$ROOT_DIR/backup.sh" --non-interactive -d "$TMP_DIR/dest" 2>/dev/null; then
  pass "--non-interactive fails cleanly when --source is omitted"
else
  fail "--non-interactive did not fail when --source was omitted"
fi

# Test 15: Interactive wizard accepts piped answers cleanly
wiz_dest="$TMP_DIR/wiz_dest"
printf '%s\n%s\n%s\n%s\n%s\n' "$TMP_DIR/src_cli" "$wiz_dest" "tar.gz" "none" "y" | \
  BACKUP_FORCE_WIZARD=1 "$ROOT_DIR/backup.sh" >/dev/null
if find "$wiz_dest" -maxdepth 1 -name 'backup_*.tar.gz' | grep -q .; then
  pass "Interactive wizard completed backup end-to-end"
else
  fail "Interactive wizard failed to create backup archive"
fi

# Test 16: Tilde expansion and path canonicalization handle spaces & trailing slashes
mkdir -p "$TMP_DIR/space dir/sub"
echo "spaced" > "$TMP_DIR/space dir/sub/file with spaces.txt"
exp_home="$(HOME="/tmp/my_home" expand_tilde "~/docs")"
canon_space="$(canonicalize_path "$TMP_DIR/space dir/./sub/../sub/")"
if [[ "$exp_home" == "/tmp/my_home/docs" ]] && [[ "$canon_space" == "$TMP_DIR/space dir/sub" ]]; then
  pass "Tilde expansion and path canonicalization work with spaces and trailing slashes"
else
  fail "Path canonicalization failed (exp='$exp_home', canon='$canon_space')"
fi

# Test 17: Paths with spaces back up cleanly
space_dest="$TMP_DIR/dest with spaces"
if "$ROOT_DIR/backup.sh" -s "$TMP_DIR/space dir" -d "$space_dest" -f tar.gz --non-interactive >/dev/null; then
  archive_sp="$(find "$space_dest" -maxdepth 1 -name 'backup_*.tar.gz' | head -n 1)"
  if [[ -n "$archive_sp" ]] && tar -tzf "$archive_sp" | grep -q "file with spaces.txt"; then
    pass "Backup handles source and destination paths containing spaces"
  else
    fail "Space-path archive missing expected file"
  fi
else
  fail "Backup failed for paths with spaces"
fi

# Test 18: Self-inclusion check rejects dest == src and auto-excludes nested dest
if ! check_self_inclusion "$TMP_DIR/src_cli" "$TMP_DIR/src_cli" 2>/dev/null; then
  pass "check_self_inclusion rejects destination equal to source"
else
  fail "check_self_inclusion allowed dest == src"
fi

nested_src="$TMP_DIR/nested_src"
nested_dest="$nested_src/backups"
mkdir -p "$nested_dest"
echo "keep_me" > "$nested_src/data.txt"
echo "ignore_me" > "$nested_dest/old.tar.gz"
if "$ROOT_DIR/backup.sh" -s "$nested_src" -d "$nested_dest" -f tar.gz --non-interactive >/dev/null 2>"$TMP_DIR/nested_err.txt"; then
  nested_arc="$(find "$nested_dest" -maxdepth 1 -name 'backup_*.tar.gz' | head -n 1)"
  if [[ -n "$nested_arc" ]] && tar -tzf "$nested_arc" | grep -q "data.txt" && ! tar -tzf "$nested_arc" | grep -q "old.tar.gz"; then
    pass "Self-inclusion guard auto-excludes nested destination directory"
  else
    fail "Nested destination was not excluded from archive"
  fi
else
  fail "Backup failed with nested destination"
fi

# Test 19: Disk space pre-flight math catches insufficient space
if has_sufficient_space 1000 5000 && ! has_sufficient_space 5000 5100; then
  pass "has_sufficient_space enforces size + safety buffer"
else
  fail "has_sufficient_space buffer check failed"
fi

# Test 20: Concurrency lock blocks overlapping runs and releases cleanly
lock_test_dir="$TMP_DIR/lock_test"
mkdir -p "$lock_test_dir"
if (
  acquire_lock "$lock_test_dir"
  # Second lock attempt in subshell must fail while first holds lock
  if (acquire_lock "$lock_test_dir" 2>/dev/null); then
    exit 1
  fi
  release_lock
  # After release, acquiring lock again must succeed
  acquire_lock "$lock_test_dir"
  release_lock
); then
  pass "Concurrency lock blocks concurrent execution and releases cleanly"
else
  fail "Concurrency lock behavior failed"
fi

# Test 21: Multi-source backup with --exclude and --exclude-from
mkdir -p "$TMP_DIR/multi_a" "$TMP_DIR/multi_b" "$TMP_DIR/multi_dest"
echo "alpha" > "$TMP_DIR/multi_a/keep.txt"
echo "skip_tmp" > "$TMP_DIR/multi_a/skip.tmp"
echo "beta" > "$TMP_DIR/multi_b/include.txt"
echo "skip_log" > "$TMP_DIR/multi_b/debug.log"
cat > "$TMP_DIR/excludes.txt" <<'EOF'
# Ignore logs
*.log
EOF

if "$ROOT_DIR/backup.sh" -s "$TMP_DIR/multi_a" -s "$TMP_DIR/multi_b" -d "$TMP_DIR/multi_dest" -f tar.gz -e '*.tmp' --exclude-from "$TMP_DIR/excludes.txt" --non-interactive >/dev/null; then
  multi_arc="$(find "$TMP_DIR/multi_dest" -maxdepth 1 -name 'backup_*.tar.gz' | head -n 1)"
  listing="$(tar -tzf "$multi_arc")"
  if [[ "$listing" == *"keep.txt"* && "$listing" == *"include.txt"* && "$listing" != *"skip.tmp"* && "$listing" != *"debug.log"* ]]; then
    pass "Multi-source backup applies --exclude and --exclude-from across all sources"
  else
    fail "Multi-source archive contents unexpected: $listing"
  fi
else
  fail "Multi-source backup command failed"
fi

# Test 22: Additional tar formats (uncompressed tar and tar.xz)
mkdir -p "$TMP_DIR/fmt_dest"
if "$ROOT_DIR/backup.sh" -s "$TMP_DIR/multi_a" -d "$TMP_DIR/fmt_dest" -f tar --non-interactive >/dev/null; then
  tar_arc="$(find "$TMP_DIR/fmt_dest" -maxdepth 1 -name 'backup_*.tar' | head -n 1)"
  if [[ -n "$tar_arc" ]] && tar -tf "$tar_arc" | grep -q "keep.txt"; then
    pass "Uncompressed tar format works"
  else
    fail "Uncompressed tar archive missing expected contents"
  fi
else
  fail "Uncompressed tar backup failed"
fi

if command -v xz >/dev/null 2>&1; then
  if "$ROOT_DIR/backup.sh" -s "$TMP_DIR/multi_a" -d "$TMP_DIR/fmt_dest" -f tar.xz --non-interactive >/dev/null; then
    xz_arc="$(find "$TMP_DIR/fmt_dest" -maxdepth 1 -name 'backup_*.tar.xz' | head -n 1)"
    if [[ -n "$xz_arc" ]] && tar -tJf "$xz_arc" | grep -q "keep.txt"; then
      pass "tar.xz format works"
    else
      fail "tar.xz archive missing expected contents"
    fi
  else
    fail "tar.xz backup failed"
  fi
else
  pass "xz not installed; skipping tar.xz test"
fi

# Test 23: SHA-256 sidecar checksum generated, --verify passes, and tamper detection fails
mkdir -p "$TMP_DIR/ver_src" "$TMP_DIR/ver_dest" "$TMP_DIR/restore_out"
printf 'important payload\n' > "$TMP_DIR/ver_src/payload.txt"
if "$ROOT_DIR/backup.sh" -s "$TMP_DIR/ver_src" -d "$TMP_DIR/ver_dest" -f tar.gz --non-interactive >/dev/null; then
  ver_arc="$(find "$TMP_DIR/ver_dest" -maxdepth 1 -name 'backup_*.tar.gz' | head -n 1)"
  if [[ -f "${ver_arc}.sha256" ]] && "$ROOT_DIR/backup.sh" --verify "$ver_arc" >/dev/null; then
    pass "Backup generates .sha256 sidecar and --verify succeeds"
  else
    fail "Missing .sha256 sidecar or --verify failed"
  fi

  # Corrupt checksum and confirm --verify rejects tampered archive
  cp "${ver_arc}.sha256" "${ver_arc}.sha256.orig"
  printf '0000000000000000000000000000000000000000000000000000000000000000  %s\n' "$(basename "$ver_arc")" > "${ver_arc}.sha256"
  if ! "$ROOT_DIR/backup.sh" --verify "$ver_arc" 2>/dev/null; then
    pass "--verify detects tampered/mismatched checksum"
  else
    fail "--verify did not catch checksum mismatch"
  fi
  mv -f "${ver_arc}.sha256.orig" "${ver_arc}.sha256"

  # Test 24: --restore --dry-run and full --restore round-trip
  if "$ROOT_DIR/backup.sh" --restore "$ver_arc" --to "$TMP_DIR/restore_out" --dry-run >/dev/null && [[ ! -e "$TMP_DIR/restore_out/ver_src" ]]; then
    pass "--restore --dry-run previews without extracting files"
  else
    fail "--restore --dry-run failed or wrote files"
  fi

  if "$ROOT_DIR/backup.sh" --restore "$ver_arc" --to "$TMP_DIR/restore_out" >/dev/null && cmp -s "$TMP_DIR/ver_src/payload.txt" "$TMP_DIR/restore_out/ver_src/payload.txt"; then
    pass "--restore extracts archive with byte-for-byte fidelity"
  else
    fail "--restore failed or content differed"
  fi
else
  fail "Backup creation for verify/restore test failed"
fi

# Test 25: Path traversal entries in archives are rejected before restore
mkdir -p "$TMP_DIR/evil_stage" "$TMP_DIR/evil_out"
echo "evil" > "$TMP_DIR/evil_stage/pwn.txt"
tar -czf "$TMP_DIR/evil.tar.gz" --transform 's,^,../,' -C "$TMP_DIR/evil_stage" pwn.txt 2>/dev/null || true
if tar -tzf "$TMP_DIR/evil.tar.gz" 2>/dev/null | grep -q '\.\.'; then
  if ! "$ROOT_DIR/backup.sh" --restore "$TMP_DIR/evil.tar.gz" --to "$TMP_DIR/evil_out" 2>/dev/null && [[ ! -e "$TMP_DIR/pwn.txt" ]]; then
    pass "Path traversal entry rejected during --restore"
  else
    fail "Path traversal archive was not blocked!"
  fi
else
  pass "tar --transform unsupported here; skipping traversal archive test"
fi

# Test 26: Encrypted backup, verify, wrong passphrase rejection, and encrypted restore
if command -v openssl >/dev/null 2>&1; then
  mkdir -p "$TMP_DIR/enc_dest" "$TMP_DIR/enc_restore"
  printf 'super-secret-passphrase\n' > "$TMP_DIR/pass.txt"
  printf 'wrong-passphrase\n' > "$TMP_DIR/wrong_pass.txt"
  chmod 600 "$TMP_DIR/pass.txt" "$TMP_DIR/wrong_pass.txt"

  if "$ROOT_DIR/backup.sh" -s "$TMP_DIR/ver_src" -d "$TMP_DIR/enc_dest" -f tar.gz --encrypt --passphrase-file "$TMP_DIR/pass.txt" --non-interactive >/dev/null; then
    enc_arc="$(find "$TMP_DIR/enc_dest" -maxdepth 1 -name 'backup_*.tar.gz.enc' | head -n 1)"
    plain_left="$(find "$TMP_DIR/enc_dest" -maxdepth 1 -name 'backup_*.tar.gz' | head -n 1 || true)"
    if [[ -n "$enc_arc" && -z "$plain_left" && -f "${enc_arc}.sha256" ]]; then
      pass "Encrypted backup produced .enc + .sha256 and removed plaintext archive"
    else
      fail "Encrypted backup artifacts unexpected (enc='$enc_arc', plain='$plain_left')"
    fi

    if "$ROOT_DIR/backup.sh" --verify "$enc_arc" --passphrase-file "$TMP_DIR/pass.txt" >/dev/null &&
      ! "$ROOT_DIR/backup.sh" --verify "$enc_arc" --passphrase-file "$TMP_DIR/wrong_pass.txt" 2>/dev/null; then
      pass "Encrypted --verify accepts valid passphrase and rejects wrong passphrase"
    else
      fail "Encrypted --verify passphrase check failed"
    fi

    if "$ROOT_DIR/backup.sh" --restore "$enc_arc" --to "$TMP_DIR/enc_restore" --passphrase-file "$TMP_DIR/pass.txt" >/dev/null &&
      cmp -s "$TMP_DIR/ver_src/payload.txt" "$TMP_DIR/enc_restore/ver_src/payload.txt"; then
      pass "Encrypted --restore round-trip succeeded"
    else
      fail "Encrypted --restore failed"
    fi
  else
    fail "Encrypted backup command failed"
  fi
else
  pass "openssl not installed; skipping encryption test"
fi

# Test 27: Retention keeps KEEP_MIN newest backups even when older than RETENTION_DAYS and prunes expired + .sha256 sidecars
mkdir -p "$TMP_DIR/ret_dir"
now_epoch="$(date +%s)"
old1_ts="$(date -d "@$((now_epoch - 20 * 86400))" +"%Y%m%d%H%M.%S")"
old2_ts="$(date -d "@$((now_epoch - 15 * 86400))" +"%Y%m%d%H%M.%S")"
old3_ts="$(date -d "@$((now_epoch - 10 * 86400))" +"%Y%m%d%H%M.%S")"
old4_ts="$(date -d "@$((now_epoch - 8 * 86400))" +"%Y%m%d%H%M.%S")"
new_ts="$(date -d "@$((now_epoch - 1 * 86400))" +"%Y%m%d%H%M.%S")"

for f_pair in \
  "backup_2026-01-01_00-00-01.tar.gz:$old1_ts" \
  "backup_2026-01-02_00-00-01.tar.gz:$old2_ts" \
  "backup_2026-01-03_00-00-01.tar.gz:$old3_ts" \
  "backup_2026-01-04_00-00-01.tar.gz:$old4_ts" \
  "backup_2026-01-05_00-00-01.tar.gz:$new_ts"; do
  fname="${f_pair%%:*}"
  fts="${f_pair##*:}"
  touch "$TMP_DIR/ret_dir/$fname" "$TMP_DIR/ret_dir/${fname}.sha256"
  touch -t "$fts" "$TMP_DIR/ret_dir/$fname" "$TMP_DIR/ret_dir/${fname}.sha256"
done

# Dry-run retention must delete nothing
"$ROOT_DIR/backup.sh" --retention-only -d "$TMP_DIR/ret_dir" -r 7 --keep-min 3 --dry-run >/dev/null
if [[ -f "$TMP_DIR/ret_dir/backup_2026-01-01_00-00-01.tar.gz" ]]; then
  pass "--retention-only --dry-run preserves all backups"
else
  fail "--retention-only --dry-run deleted files"
fi

# Real retention with keep-min=3 and retention=7 must keep 3 newest (03, 04, 05) and delete 01, 02 + their .sha256
"$ROOT_DIR/backup.sh" --retention-only -d "$TMP_DIR/ret_dir" -r 7 --keep-min 3 >/dev/null
if [[ ! -f "$TMP_DIR/ret_dir/backup_2026-01-01_00-00-01.tar.gz" ]] &&
   [[ ! -f "$TMP_DIR/ret_dir/backup_2026-01-01_00-00-01.tar.gz.sha256" ]] &&
   [[ ! -f "$TMP_DIR/ret_dir/backup_2026-01-02_00-00-01.tar.gz" ]] &&
   [[ -f "$TMP_DIR/ret_dir/backup_2026-01-03_00-00-01.tar.gz" ]] &&
   [[ -f "$TMP_DIR/ret_dir/backup_2026-01-04_00-00-01.tar.gz" ]] &&
   [[ -f "$TMP_DIR/ret_dir/backup_2026-01-05_00-00-01.tar.gz" ]]; then
  pass "Retention protects keep-min newest backups and removes expired archives + sidecars"
else
  fail "Retention pruning did not keep/delete expected files"
fi

# Test 28: Failed backup does NOT delete old backups
mkdir -p "$TMP_DIR/fail_ret"
touch "$TMP_DIR/fail_ret/backup_2020-01-01_00-00-01.tar.gz"
touch -t "$old1_ts" "$TMP_DIR/fail_ret/backup_2020-01-01_00-00-01.tar.gz"
if ! "$ROOT_DIR/backup.sh" -s "$TMP_DIR/missing_src_123" -d "$TMP_DIR/fail_ret" -r 7 --keep-min 0 --non-interactive 2>/dev/null &&
   [[ -f "$TMP_DIR/fail_ret/backup_2020-01-01_00-00-01.tar.gz" ]]; then
  pass "Failed backup preserves existing archives without running retention cleanup"
else
  fail "Failed backup triggered cleanup or unexpectedly succeeded"
fi

# Test 29: Idempotent non-interactive cron scheduling, listing, and unschedule (mocked crontab)
mkdir -p "$TMP_DIR/mock_bin" "$TMP_DIR/cron_src" "$TMP_DIR/cron dest"
echo "cron_data" > "$TMP_DIR/cron_src/data.txt"
: > "$TMP_DIR/mock_crontab.txt"

cat > "$TMP_DIR/mock_bin/crontab" <<EOF
#!/usr/bin/env bash
set -euo pipefail
STORE="$TMP_DIR/mock_crontab.txt"
if [[ "\${1:-}" == "-l" ]]; then
  cat "\$STORE"
elif [[ "\${1:-}" == "-" ]]; then
  cat > "\$STORE"
else
  exit 1
fi
EOF
chmod +x "$TMP_DIR/mock_bin/crontab"

# Seed an unrelated user cron line to confirm it is preserved
echo "15 3 * * * /usr/local/bin/other_job" > "$TMP_DIR/mock_crontab.txt"

PATH="$TMP_DIR/mock_bin:$PATH" "$ROOT_DIR/backup.sh" -s "$TMP_DIR/cron_src" -d "$TMP_DIR/cron dest" -f tar.gz -i 6 --schedule --job-id testjob --non-interactive >/dev/null
PATH="$TMP_DIR/mock_bin:$PATH" "$ROOT_DIR/backup.sh" -s "$TMP_DIR/cron_src" -d "$TMP_DIR/cron dest" -f tar.gz -i 12 --schedule --job-id testjob --non-interactive >/dev/null

job_count="$(grep -c '# automated-backup-script:testjob' "$TMP_DIR/mock_crontab.txt" || true)"
listed="$(PATH="$TMP_DIR/mock_bin:$PATH" "$ROOT_DIR/backup.sh" --list-schedules)"
if (( job_count == 1 )) &&
   grep -q '15 3 \* \* \* /usr/local/bin/other_job' "$TMP_DIR/mock_crontab.txt" &&
   [[ "$listed" == *"0 */12 * * *"* && "$listed" == *"--non-interactive"* && "$listed" == *"'$TMP_DIR/cron dest'"* ]]; then
  pass "Cron scheduling is idempotent, non-interactive, properly quoted, and preserves existing jobs"
else
  fail "Cron scheduling failed (count=$job_count, listed=$listed)"
fi

PATH="$TMP_DIR/mock_bin:$PATH" "$ROOT_DIR/backup.sh" --unschedule --job-id testjob >/dev/null
if ! grep -q '# automated-backup-script:testjob' "$TMP_DIR/mock_crontab.txt" &&
   grep -q '15 3 \* \* \* /usr/local/bin/other_job' "$TMP_DIR/mock_crontab.txt"; then
  pass "--unschedule removes managed cron entry cleanly without touching other jobs"
else
  fail "--unschedule failed"
fi

# Test 30: Invalid --cron expression fails fast
if ! "$ROOT_DIR/backup.sh" -s "$TMP_DIR/cron_src" -d "$TMP_DIR/cron dest" --schedule --cron "invalid expr" --non-interactive 2>/dev/null; then
  pass "Invalid --cron expression rejected cleanly"
else
  fail "Invalid --cron expression was accepted"
fi

echo "Summary: $PASS_COUNT passed, $FAIL_COUNT failed"
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
