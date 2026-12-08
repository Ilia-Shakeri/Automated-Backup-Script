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

# Source backup.sh to test Step 2 defensive functions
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
if run_archive "tar" "$TMP_DIR/nonexistent_source" "$TMP_DIR/dest/fail.tar.gz" 2>/dev/null; then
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

# Test 8: check_system_paths uses path boundary (allows /etcetera, blocks /etc as non-root)
if (( EUID != 0 )); then
  if check_system_paths "/etcetera" 2>/dev/null && ! check_system_paths "/etc/passwd" 2>/dev/null; then
    pass "check_system_paths enforces boundary checks for system directories"
  else
    fail "check_system_paths boundary check failed"
  fi
else
  pass "Running as root; skipping non-root check_system_paths test"
fi

echo "Summary: $PASS_COUNT passed, $FAIL_COUNT failed"
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
