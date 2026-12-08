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
  if shellcheck -x "$ROOT_DIR/Automated Backup Script.sh" "$ROOT_DIR/tests/run_tests.sh"; then
    pass "ShellCheck passed on wrapper and test suite"
  else
    fail "ShellCheck failed on wrapper or test suite"
  fi
else
  echo "INFO: shellcheck not installed; skipping static lint"
fi

# Verify wrapper emits deprecation warning to stderr when delegating
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
cat > "$TMP_DIR/mock_target.sh" <<'EOF'
#!/usr/bin/env bash
echo "DELEGATED:$*"
EOF
chmod +x "$TMP_DIR/mock_target.sh"

# Test wrapper with a temporary copy pointing to mock backup.sh
cp "$ROOT_DIR/Automated Backup Script.sh" "$TMP_DIR/Automated Backup Script.sh"
mv "$TMP_DIR/mock_target.sh" "$TMP_DIR/backup.sh"
chmod +x "$TMP_DIR/Automated Backup Script.sh"

wrapper_stdout="$("$TMP_DIR/Automated Backup Script.sh" --test-arg 2>"$TMP_DIR/stderr.txt")"
wrapper_stderr="$(cat "$TMP_DIR/stderr.txt")"

if [[ "$wrapper_stdout" == "DELEGATED:--test-arg" ]] && [[ "$wrapper_stderr" == *"deprecated"* ]]; then
  pass "Deprecated wrapper delegates arguments and warns on stderr"
else
  fail "Deprecated wrapper behavior unexpected (stdout='$wrapper_stdout', stderr='$wrapper_stderr')"
fi

echo "Summary: $PASS_COUNT passed, $FAIL_COUNT failed"
if [[ "$FAIL_COUNT" -ne 0 ]]; then
  exit 1
fi
