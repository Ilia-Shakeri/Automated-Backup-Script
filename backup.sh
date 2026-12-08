#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

[[ -n "${SCRIPT_VERSION:-}" ]] || readonly SCRIPT_VERSION="2.0.0"
SECONDS=0

# Runtime defaults
declare -a SOURCES=()
declare -a EXCLUDES=()
declare -a AUTO_EXCLUDES=()
BACKUP_DIR=""
FORMAT="tar.gz"
BACKUP_INTERVAL=""
SCHEDULE=0
CRON_EXPR=""
JOB_ID=""
LIST_SCHEDULES=0
UNSCHEDULE=0
RETENTION_ONLY=0
RETENTION_DAYS=7
KEEP_MIN=3
EXCLUDE_FILE=""
CONFIG_FILE=""
DRY_RUN=0
NON_INTERACTIVE=0
AUTO_YES=0
VERBOSE=0
QUIET=0
SKIP_SPACE_CHECK=0
VERIFY=1
VERIFY_TARGET=""
RESTORE_TARGET=""
RESTORE_DIR=""
ENCRYPT=0
PASSPHRASE_FILE=""

LOG_FILE=""
MAX_LOG_BYTES="${BACKUP_MAX_LOG_BYTES:-5242880}"
LOG_ROTATE_COUNT="${BACKUP_LOG_ROTATE_COUNT:-3}"
TEMP_ARCHIVE=""
declare -a TEMP_FILES=()
LOCK_FILE=""
LOCK_DIR=""
LOCK_FD=""

# System directories that typically require elevated privileges to read completely
SYSTEM_PATHS=("/etc" "/var" "/root" "/usr" "/boot" "/bin" "/sbin")

usage() {
  cat <<'EOF'
Usage: backup.sh [OPTIONS]

Automated Backup Script - Create, schedule, and manage compressed backups.

Options:
  -s, --source <path>          Source file or directory to back up (repeatable)
  -d, --dest <dir>             Backup destination directory (default: ~/backup)
  -f, --format <fmt>           Archive format: tar.gz, tar, tar.xz, tar.zst, zip (default: tar.gz)
  -i, --interval <hours>       Backup interval in hours (1-24)
      --cron <expr>            Custom 5-field cron expression (used with --schedule)
      --schedule               Install/update idempotent cron schedule
      --job-id <id>            Identifier tag for managed cron job
      --list-schedules         List cron jobs managed by backup.sh
      --unschedule             Remove managed cron job for --dest / --job-id
  -r, --retention-days <days>  Delete backups older than N days, 0 to disable (default: 7)
      --keep-min <count>       Minimum recent backups to retain (default: 3)
      --retention-only         Run retention cleanup on --dest without creating a backup
  -e, --exclude <pattern>      Exclude pattern passed to archiver (repeatable)
      --exclude-from <file>    Read exclude patterns from file
  -c, --config <file>          Load settings from a key=value config file
      --verify <archive>       Verify an existing backup archive and its SHA-256 checksum
      --restore <archive>      Restore an archive into --to directory
      --to <dir>               Target directory for --restore (default: current directory)
      --no-verify              Skip automatic post-backup integrity verification
      --encrypt                Encrypt backup archive with AES-256-CBC (OpenSSL PBKDF2)
      --passphrase-file <file> Passphrase file for --encrypt / encrypted --verify or --restore
      --skip-space-check       Bypass pre-flight destination free space check
  -n, --dry-run                Preview actions without writing archives or deleting files
  -y, --yes                    Skip confirmation prompt
      --non-interactive        Fail instead of prompting for missing inputs
  -v, --verbose                Enable debug logging
  -q, --quiet                  Suppress informational stdout messages
  -h, --help                   Show this help message and exit
      --version                Show version information and exit

Examples:
  backup.sh                                          # Interactive setup wizard
  backup.sh -s ~/docs -d ~/backups -f tar.gz -y      # Non-interactive single backup
  backup.sh -c examples/backup.conf.example -y -n    # Dry-run using config file
EOF
}

timestamp_iso() {
  date +"%Y-%m-%dT%H:%M:%S%z"
}

write_log_line() {
  local level="$1"
  local message="$2"
  local line
  line="[$(timestamp_iso)] [$level] $message"

  if [[ "$level" == "ERROR" || "$level" == "WARN" ]]; then
    printf '%s\n' "$line" >&2
  elif [[ "$level" == "DEBUG" ]]; then
    if (( VERBOSE == 1 && QUIET == 0 )); then
      printf '%s\n' "$line"
    fi
  else
    if (( QUIET == 0 )); then
      printf '%s\n' "$line"
    fi
  fi

  if [[ -n "${LOG_FILE:-}" && -f "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
    printf '%s\n' "$line" >> "$LOG_FILE"
  fi
}

log_debug() { write_log_line "DEBUG" "$1"; }
log_info()  { write_log_line "INFO" "$1"; }
log_warn()  { write_log_line "WARN" "$1"; }
log_error() { write_log_line "ERROR" "$1"; }

trim_ws() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

strip_matching_quotes() {
  local s="$1"
  if [[ ${#s} -ge 2 ]]; then
    if [[ ( "${s:0:1}" == '"' && "${s: -1}" == '"' ) || ( "${s:0:1}" == "'" && "${s: -1}" == "'" ) ]]; then
      s="${s:1:${#s}-2}"
    fi
  fi
  printf '%s' "$s"
}

expand_tilde() {
  local path="$1"
  if [[ "$path" == "~" ]]; then
    printf '%s' "$HOME"
  elif [[ "$path" == "~/"* ]]; then
    printf '%s/%s' "$HOME" "${path:2}"
  else
    printf '%s' "$path"
  fi
}

canonicalize_path() {
  local raw="$1"
  raw="$(expand_tilde "$raw")"

  if command -v realpath >/dev/null 2>&1; then
    local resolved=""
    if resolved="$(realpath -m "$raw" 2>/dev/null)"; then
      printf '%s' "$resolved"
      return 0
    fi
  fi

  # Portable fallback when realpath -m is unavailable
  local prefix=""
  if [[ "$raw" != /* ]]; then
    raw="$(pwd -P)/$raw"
  fi
  local -a parts=()
  local IFS='/'
  local seg
  for seg in $raw; do
    case "$seg" in
      ""|".") continue ;;
      "..")
        if (( ${#parts[@]} > 0 )); then
          unset 'parts[${#parts[@]}-1]'
        fi
        ;;
      *) parts+=("$seg") ;;
    esac
  done
  if (( ${#parts[@]} == 0 )); then
    printf '/'
  else
    printf '/%s' "${parts[*]}"
  fi
}

is_subpath() {
  local child="$1"
  local parent="$2"

  [[ "$child" == "$parent" ]] && return 0
  if [[ "$parent" == "/" ]]; then
    [[ "$child" == /* ]] && return 0
  fi
  [[ "$child" == "$parent/"* ]]
}

nearest_existing_ancestor() {
  local path="$1"
  while [[ ! -e "$path" ]]; do
    local parent
    parent="$(dirname "$path")"
    [[ "$parent" == "$path" ]] && break
    path="$parent"
  done
  printf '%s' "$path"
}

parse_bool() {
  local val="${1,,}"
  case "$val" in
    1|true|yes|on) printf '1' ;;
    0|false|no|off) printf '0' ;;
    *) return 1 ;;
  esac
}

validate_format() {
  local fmt="${1,,}"
  case "$fmt" in
    tar|tar.gz|tgz|tar.xz|tar.zst|zip)
      if [[ "$fmt" == "tgz" ]]; then
        printf 'tar.gz'
      else
        printf '%s' "$fmt"
      fi
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

load_config_file() {
  local file="$1"
  if [[ ! -f "$file" || ! -r "$file" ]]; then
    log_error "Config file not found or unreadable: $file"
    return 1
  fi
  if [[ -L "$file" ]]; then
    log_warn "Loading symlinked config file: $file"
  fi

  local line_no=0
  local raw_line=""
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    line_no=$((line_no + 1))
    local line
    line="$(trim_ws "${raw_line%$'\r'}")"
    [[ -z "$line" || "${line:0:1}" == "#" ]] && continue

    if [[ "$line" != *"="* ]]; then
      log_error "Invalid config syntax at $file:$line_no (expected KEY=VALUE)"
      return 1
    fi

    local key="${line%%=*}"
    local val="${line#*=}"
    key="$(trim_ws "$key")"
    val="$(strip_matching_quotes "$(trim_ws "$val")")"

    case "$key" in
      SOURCE)
        if [[ -n "$val" ]]; then
          SOURCES+=("$val")
        fi
        ;;
      BACKUP_DIR)
        BACKUP_DIR="$val"
        ;;
      FORMAT)
        if ! FORMAT="$(validate_format "$val")"; then
          log_error "Invalid FORMAT '$val' in $file:$line_no"
          return 1
        fi
        ;;
      BACKUP_INTERVAL)
        if [[ -n "$val" ]]; then
          if [[ ! "$val" =~ ^[0-9]+$ ]] || (( val < 1 || val > 24 )); then
            log_error "Invalid BACKUP_INTERVAL '$val' in $file:$line_no (expected 1-24)"
            return 1
          fi
          BACKUP_INTERVAL="$val"
        fi
        ;;
      SCHEDULE)
        if ! SCHEDULE="$(parse_bool "$val")"; then
          log_error "Invalid boolean SCHEDULE '$val' in $file:$line_no"
          return 1
        fi
        ;;
      CRON_EXPR)
        CRON_EXPR="$val"
        ;;
      JOB_ID)
        JOB_ID="$val"
        ;;
      RETENTION_DAYS)
        if [[ ! "$val" =~ ^[0-9]+$ ]]; then
          log_error "Invalid RETENTION_DAYS '$val' in $file:$line_no"
          return 1
        fi
        RETENTION_DAYS="$val"
        ;;
      KEEP_MIN)
        if [[ ! "$val" =~ ^[0-9]+$ ]]; then
          log_error "Invalid KEEP_MIN '$val' in $file:$line_no"
          return 1
        fi
        KEEP_MIN="$val"
        ;;
      EXCLUDE)
        [[ -n "$val" ]] && EXCLUDES+=("$val")
        ;;
      EXCLUDE_FILE)
        EXCLUDE_FILE="$val"
        ;;
      MAX_LOG_BYTES)
        if [[ ! "$val" =~ ^[0-9]+$ ]]; then
          log_error "Invalid MAX_LOG_BYTES '$val' in $file:$line_no"
          return 1
        fi
        MAX_LOG_BYTES="$val"
        ;;
      LOG_ROTATE_COUNT)
        if [[ ! "$val" =~ ^[0-9]+$ ]]; then
          log_error "Invalid LOG_ROTATE_COUNT '$val' in $file:$line_no"
          return 1
        fi
        LOG_ROTATE_COUNT="$val"
        ;;
      SKIP_SPACE_CHECK)
        if ! SKIP_SPACE_CHECK="$(parse_bool "$val")"; then
          log_error "Invalid boolean SKIP_SPACE_CHECK '$val' in $file:$line_no"
          return 1
        fi
        ;;
      DRY_RUN)
        if ! DRY_RUN="$(parse_bool "$val")"; then
          log_error "Invalid boolean DRY_RUN '$val' in $file:$line_no"
          return 1
        fi
        ;;
      VERBOSE)
        if ! VERBOSE="$(parse_bool "$val")"; then
          log_error "Invalid boolean VERBOSE '$val' in $file:$line_no"
          return 1
        fi
        ;;
      QUIET)
        if ! QUIET="$(parse_bool "$val")"; then
          log_error "Invalid boolean QUIET '$val' in $file:$line_no"
          return 1
        fi
        ;;
      VERIFY)
        if ! VERIFY="$(parse_bool "$val")"; then
          log_error "Invalid boolean VERIFY '$val' in $file:$line_no"
          return 1
        fi
        ;;
      ENCRYPT)
        if ! ENCRYPT="$(parse_bool "$val")"; then
          log_error "Invalid boolean ENCRYPT '$val' in $file:$line_no"
          return 1
        fi
        ;;
      PASSPHRASE_FILE)
        PASSPHRASE_FILE="$val"
        ;;
      *)
        log_error "Unknown config key '$key' at $file:$line_no"
        return 1
        ;;
    esac
  done < "$file"
  return 0
}

require_arg_value() {
  local opt="$1"
  local argc="$2"
  if (( argc < 2 )); then
    log_error "Option '$opt' requires a value."
    return 1
  fi
}

parse_cli_args() {
  local -a args=("$@")
  local i=0
  while (( i < ${#args[@]} )); do
    case "${args[$i]}" in
      -c|--config)
        if (( i + 1 >= ${#args[@]} )); then
          log_error "Option '${args[$i]}' requires a file path."
          return 1
        fi
        CONFIG_FILE="${args[$((i + 1))]}"
        i=$((i + 2))
        ;;
      --config=*)
        CONFIG_FILE="${args[$i]#--config=}"
        i=$((i + 1))
        ;;
      *)
        i=$((i + 1))
        ;;
    esac
  done

  if [[ -n "$CONFIG_FILE" ]]; then
    load_config_file "$CONFIG_FILE"
  fi

  local cli_sources_reset=0

  while (( $# > 0 )); do
    case "$1" in
      -s|--source)
        require_arg_value "$1" "$#"
        if (( cli_sources_reset == 0 )); then
          SOURCES=()
          cli_sources_reset=1
        fi
        SOURCES+=("$2")
        shift 2
        ;;
      --source=*)
        if (( cli_sources_reset == 0 )); then
          SOURCES=()
          cli_sources_reset=1
        fi
        SOURCES+=("${1#--source=}")
        shift
        ;;
      -d|--dest)
        require_arg_value "$1" "$#"
        BACKUP_DIR="$2"
        shift 2
        ;;
      --dest=*)
        BACKUP_DIR="${1#--dest=}"
        shift
        ;;
      -f|--format)
        require_arg_value "$1" "$#"
        if ! FORMAT="$(validate_format "$2")"; then
          log_error "Invalid format '$2'. Supported: tar.gz, tar, tar.xz, tar.zst, zip"
          return 1
        fi
        shift 2
        ;;
      --format=*)
        local fmt_val="${1#--format=}"
        if ! FORMAT="$(validate_format "$fmt_val")"; then
          log_error "Invalid format '$fmt_val'. Supported: tar.gz, tar, tar.xz, tar.zst, zip"
          return 1
        fi
        shift
        ;;
      -i|--interval)
        require_arg_value "$1" "$#"
        if [[ ! "$2" =~ ^[0-9]+$ ]] || (( $2 < 1 || $2 > 24 )); then
          log_error "Invalid interval '$2'. Must be an integer between 1 and 24."
          return 1
        fi
        BACKUP_INTERVAL="$2"
        shift 2
        ;;
      --interval=*)
        local int_val="${1#--interval=}"
        if [[ ! "$int_val" =~ ^[0-9]+$ ]] || (( int_val < 1 || int_val > 24 )); then
          log_error "Invalid interval '$int_val'. Must be an integer between 1 and 24."
          return 1
        fi
        BACKUP_INTERVAL="$int_val"
        shift
        ;;
      --schedule)
        SCHEDULE=1
        shift
        ;;
      --cron)
        require_arg_value "$1" "$#"
        CRON_EXPR="$2"
        shift 2
        ;;
      --cron=*)
        CRON_EXPR="${1#--cron=}"
        shift
        ;;
      --job-id)
        require_arg_value "$1" "$#"
        JOB_ID="$2"
        shift 2
        ;;
      --job-id=*)
        JOB_ID="${1#--job-id=}"
        shift
        ;;
      --list-schedules)
        LIST_SCHEDULES=1
        shift
        ;;
      --unschedule)
        UNSCHEDULE=1
        shift
        ;;
      --retention-only)
        RETENTION_ONLY=1
        shift
        ;;
      -r|--retention-days)
        require_arg_value "$1" "$#"
        if [[ ! "$2" =~ ^[0-9]+$ ]]; then
          log_error "Invalid retention days '$2'. Must be a non-negative integer."
          return 1
        fi
        RETENTION_DAYS="$2"
        shift 2
        ;;
      --retention-days=*)
        local ret_val="${1#--retention-days=}"
        if [[ ! "$ret_val" =~ ^[0-9]+$ ]]; then
          log_error "Invalid retention days '$ret_val'. Must be a non-negative integer."
          return 1
        fi
        RETENTION_DAYS="$ret_val"
        shift
        ;;
      --keep-min)
        require_arg_value "$1" "$#"
        if [[ ! "$2" =~ ^[0-9]+$ ]]; then
          log_error "Invalid --keep-min '$2'. Must be a non-negative integer."
          return 1
        fi
        KEEP_MIN="$2"
        shift 2
        ;;
      --keep-min=*)
        local km_val="${1#--keep-min=}"
        if [[ ! "$km_val" =~ ^[0-9]+$ ]]; then
          log_error "Invalid --keep-min '$km_val'. Must be a non-negative integer."
          return 1
        fi
        KEEP_MIN="$km_val"
        shift
        ;;
      -e|--exclude)
        require_arg_value "$1" "$#"
        EXCLUDES+=("$2")
        shift 2
        ;;
      --exclude=*)
        EXCLUDES+=("${1#--exclude=}")
        shift
        ;;
      --exclude-from)
        require_arg_value "$1" "$#"
        EXCLUDE_FILE="$2"
        shift 2
        ;;
      --exclude-from=*)
        EXCLUDE_FILE="${1#--exclude-from=}"
        shift
        ;;
      -c|--config)
        require_arg_value "$1" "$#"
        shift 2
        ;;
      --config=*)
        shift
        ;;
      --skip-space-check)
        SKIP_SPACE_CHECK=1
        shift
        ;;
      --no-verify)
        VERIFY=0
        shift
        ;;
      --verify)
        require_arg_value "$1" "$#"
        VERIFY_TARGET="$2"
        shift 2
        ;;
      --verify=*)
        VERIFY_TARGET="${1#--verify=}"
        shift
        ;;
      --restore)
        require_arg_value "$1" "$#"
        RESTORE_TARGET="$2"
        shift 2
        ;;
      --restore=*)
        RESTORE_TARGET="${1#--restore=}"
        shift
        ;;
      --to)
        require_arg_value "$1" "$#"
        RESTORE_DIR="$2"
        shift 2
        ;;
      --to=*)
        RESTORE_DIR="${1#--to=}"
        shift
        ;;
      --encrypt)
        ENCRYPT=1
        shift
        ;;
      --passphrase-file)
        require_arg_value "$1" "$#"
        PASSPHRASE_FILE="$2"
        shift 2
        ;;
      --passphrase-file=*)
        PASSPHRASE_FILE="${1#--passphrase-file=}"
        shift
        ;;
      -n|--dry-run)
        DRY_RUN=1
        shift
        ;;
      -y|--yes)
        AUTO_YES=1
        shift
        ;;
      --non-interactive)
        NON_INTERACTIVE=1
        AUTO_YES=1
        shift
        ;;
      -v|--verbose)
        VERBOSE=1
        shift
        ;;
      -q|--quiet)
        QUIET=1
        shift
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      --version)
        printf 'backup.sh %s\n' "$SCRIPT_VERSION"
        exit 0
        ;;
      --)
        shift
        while (( $# > 0 )); do
          SOURCES+=("$1")
          shift
        done
        ;;
      -*)
        log_error "Unknown option: $1 (try --help)"
        return 1
        ;;
      *)
        SOURCES+=("$1")
        shift
        ;;
    esac
  done
  return 0
}

rotate_log_if_needed() {
  local file="$1"
  local max_bytes="${2:-5242880}"
  local keep_count="${3:-3}"

  [[ -f "$file" && ! -L "$file" ]] || return 0
  [[ "$max_bytes" =~ ^[0-9]+$ ]] || return 0
  (( max_bytes > 0 )) || return 0

  local size
  size="$(wc -c < "$file" | tr -d '[:space:]')"
  if (( size >= max_bytes )); then
    local i
    for (( i = keep_count; i >= 1; i-- )); do
      local prev=$((i - 1))
      if (( prev == 0 )); then
        mv -f "$file" "${file}.1"
      elif [[ -f "${file}.${prev}" ]]; then
        mv -f "${file}.${prev}" "${file}.${i}"
      fi
    done
  fi
}

init_log_file() {
  local file="$1"
  local dir
  dir="$(dirname "$file")"

  mkdir -p "$dir"
  if [[ -L "$file" ]]; then
    log_error "Refusing to write to symlinked log file: $file"
    return 1
  fi

  rotate_log_if_needed "$file" "$MAX_LOG_BYTES" "$LOG_ROTATE_COUNT"

  if [[ ! -e "$file" ]]; then
    (
      umask 027
      : > "$file"
    )
  fi
  chmod 640 "$file"
  LOG_FILE="$file"
}

register_temp_file() {
  TEMP_FILES+=("$1")
}

acquire_lock() {
  local lock_base="$1"
  LOCK_FILE="${lock_base}/.backup.lock"

  if command -v flock >/dev/null 2>&1; then
    exec 9>"$LOCK_FILE"
    if ! flock -n 9; then
      log_error "Another backup process holds lock: $LOCK_FILE"
      exec 9>&-
      return 1
    fi
    LOCK_FD=9
    printf '%s\n' "$$" >&9
    return 0
  fi

  # Portable atomic mkdir lock fallback (with stale PID recovery)
  local lock_dir="${lock_base}/.backup.lock.d"
  if mkdir "$lock_dir" 2>/dev/null; then
    LOCK_DIR="$lock_dir"
    printf '%s\n' "$$" > "$lock_dir/pid"
    return 0
  fi

  if [[ -f "$lock_dir/pid" ]]; then
    local old_pid
    old_pid="$(tr -d '[:space:]' < "$lock_dir/pid" 2>/dev/null || true)"
    if [[ "$old_pid" =~ ^[0-9]+$ ]] && ! kill -0 "$old_pid" 2>/dev/null; then
      log_warn "Removing stale lock held by exited PID $old_pid"
      rm -rf -- "$lock_dir"
      if mkdir "$lock_dir" 2>/dev/null; then
        LOCK_DIR="$lock_dir"
        printf '%s\n' "$$" > "$lock_dir/pid"
        return 0
      fi
    fi
  fi

  log_error "Another backup process holds lock: $lock_dir"
  return 1
}

release_lock() {
  if [[ -n "${LOCK_FD:-}" ]]; then
    flock -u "$LOCK_FD" 2>/dev/null || true
    eval "exec ${LOCK_FD}>&-" 2>/dev/null || true
    LOCK_FD=""
  fi
  if [[ -n "${LOCK_DIR:-}" && -d "$LOCK_DIR" ]]; then
    rm -rf -- "$LOCK_DIR"
    LOCK_DIR=""
  fi
}

cleanup() {
  local exit_code=$?

  if [[ -n "${TEMP_ARCHIVE:-}" && -e "$TEMP_ARCHIVE" ]]; then
    rm -f -- "$TEMP_ARCHIVE"
  fi

  local f
  for f in "${TEMP_FILES[@]:-}"; do
    if [[ -n "$f" && -e "$f" ]]; then
      rm -rf -- "$f"
    fi
  done

  release_lock

  if (( exit_code != 0 )); then
    local msg="[$(timestamp_iso)] [ERROR] Backup script aborted with exit code $exit_code"
    printf '%s\n' "$msg" >&2
    if [[ -n "${LOG_FILE:-}" && -f "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
      printf '%s\n' "$msg" >> "$LOG_FILE" || true
    fi
  fi

  return "$exit_code"
}

check_dependencies() {
  local format="${1:-tar.gz}"
  local -a required_cmds=("tar" "du" "df" "awk" "find" "date" "wc" "tail")
  local -a missing=()

  case "$format" in
    tar.gz) required_cmds+=("gzip") ;;
    tar.xz) required_cmds+=("xz") ;;
    tar.zst) required_cmds+=("zstd") ;;
    zip) required_cmds+=("zip") ;;
    tar) ;;
  esac

  if (( ENCRYPT == 1 )); then
    required_cmds+=("openssl")
  fi

  local cmd
  for cmd in "${required_cmds[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    log_error "Missing required dependencies for format '$format': ${missing[*]}"
    return 1
  fi
  return 0
}

check_system_paths() {
  local src_dir="$1"
  local path
  for path in "${SYSTEM_PATHS[@]}"; do
    if [[ "$src_dir" == "$path" || "$src_dir" == "$path/"* ]]; then
      if [[ "$EUID" -ne 0 ]]; then
        log_error "Backup for system path '$src_dir' requires root access."
        return 1
      fi
    fi
  done
  return 0
}

validate_source_path() {
  local src="$1"
  if [[ ! -e "$src" ]]; then
    log_error "Source path does not exist: $src"
    return 1
  fi
  if [[ ! -r "$src" ]]; then
    log_error "Source path is not readable: $src"
    return 1
  fi
  if [[ -d "$src" && ! -x "$src" ]]; then
    log_error "Source directory is not traversable (missing +x): $src"
    return 1
  fi
  check_system_paths "$src"
}

validate_dest_dir() {
  local dest="$1"
  if [[ -e "$dest" ]]; then
    if [[ ! -d "$dest" ]]; then
      log_error "Backup destination exists and is not a directory: $dest"
      return 1
    fi
    if [[ ! -w "$dest" || ! -x "$dest" ]]; then
      log_error "Backup destination is not writable: $dest"
      return 1
    fi
  else
    local ancestor
    ancestor="$(nearest_existing_ancestor "$dest")"
    if [[ ! -d "$ancestor" || ! -w "$ancestor" || ! -x "$ancestor" ]]; then
      log_error "Cannot create backup destination '$dest': ancestor '$ancestor' is not writable"
      return 1
    fi
  fi
  return 0
}

check_self_inclusion() {
  local dest="$1"
  shift
  AUTO_EXCLUDES=()

  local src
  for src in "$@"; do
    if [[ "$dest" == "$src" ]]; then
      log_error "Backup destination '$dest' cannot be the same as source '$src'."
      return 1
    fi
    if is_subpath "$dest" "$src"; then
      local rel=""
      if [[ "$src" == "/" ]]; then
        rel="${dest#/}"
      else
        rel="${dest#"$src"/}"
      fi
      local base_src
      base_src="$(basename "$src")"
      AUTO_EXCLUDES+=("${base_src}/${rel}")
      log_warn "Destination '$dest' is inside source '$src'; automatically excluding '${base_src}/${rel}'."
    fi
  done
  return 0
}

has_sufficient_space() {
  local required_kb="$1"
  local avail_kb="$2"
  # Require estimated size + 5% safety buffer (minimum 1024 KB headroom)
  local buffer_kb=$(( required_kb / 20 ))
  (( buffer_kb < 1024 )) && buffer_kb=1024
  local needed_kb=$(( required_kb + buffer_kb ))
  (( avail_kb >= needed_kb ))
}

check_disk_space() {
  local dest="$1"
  shift
  (( SKIP_SPACE_CHECK == 1 )) && return 0

  local probe_dir
  probe_dir="$(nearest_existing_ancestor "$dest")"

  local avail_kb
  avail_kb="$(df -Pk "$probe_dir" | awk 'NR==2 {print $4}')"
  if [[ ! "$avail_kb" =~ ^[0-9]+$ ]]; then
    log_warn "Unable to determine free disk space for '$probe_dir'; skipping check."
    return 0
  fi

  local total_kb=0
  local src
  for src in "$@"; do
    local src_kb
    src_kb="$(du -sk "$src" 2>/dev/null | awk '{print $1}')"
    if [[ "$src_kb" =~ ^[0-9]+$ ]]; then
      total_kb=$((total_kb + src_kb))
    fi
  done

  log_debug "Estimated source size: ${total_kb} KB; available at '$probe_dir': ${avail_kb} KB"
  if ! has_sufficient_space "$total_kb" "$avail_kb"; then
    log_error "Insufficient disk space in '$probe_dir': need ~${total_kb} KB (+buffer), only ${avail_kb} KB available."
    return 1
  fi
  return 0
}

prompt_interactive_wizard() {
  echo "Welcome To Automated Backup Script (v$SCRIPT_VERSION)"

  if (( ${#SOURCES[@]} == 0 )); then
    local default_src="$HOME"
    local src_input=""
    while true; do
      read -r -p "Enter the directory/file to backup (Enter for $default_src): " src_input
      src_input="$(canonicalize_path "${src_input:-$default_src}")"
      if validate_source_path "$src_input"; then
        SOURCES=("$src_input")
        break
      fi
    done
  fi

  if [[ -z "$BACKUP_DIR" ]]; then
    local default_backup="$HOME/backup"
    local dest_input=""
    while true; do
      read -r -p "Enter the backup destination (Enter for $default_backup): " dest_input
      dest_input="$(canonicalize_path "${dest_input:-$default_backup}")"
      if validate_dest_dir "$dest_input"; then
        BACKUP_DIR="$dest_input"
        break
      fi
    done
  fi

  local fmt_input=""
  while true; do
    read -r -p "Choose backup format (tar.gz, tar, tar.xz, tar.zst, zip) [Enter for $FORMAT]: " fmt_input
    fmt_input="${fmt_input:-$FORMAT}"
    if FORMAT="$(validate_format "$fmt_input")"; then
      break
    else
      log_error "Invalid format '$fmt_input'."
    fi
  done

  if [[ -z "$BACKUP_INTERVAL" ]]; then
    local int_input=""
    while true; do
      read -r -p "Schedule interval in hours (1-24, or 'none' to skip cron) [Enter for none]: " int_input
      int_input="${int_input:-none}"
      if [[ "${int_input,,}" == "none" ]]; then
        SCHEDULE=0
        BACKUP_INTERVAL=""
        break
      elif [[ "$int_input" =~ ^[0-9]+$ ]] && (( int_input >= 1 && int_input <= 24 )); then
        BACKUP_INTERVAL="$int_input"
        SCHEDULE=1
        break
      else
        log_error "Please enter a number between 1 and 24, or 'none'."
      fi
    done
  fi
}

load_exclude_file() {
  local file="$1"
  if [[ ! -f "$file" || ! -r "$file" ]]; then
    log_error "Exclude file not found or unreadable: $file"
    return 1
  fi
  local raw_line=""
  while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
    local pat
    pat="$(trim_ws "${raw_line%$'\r'}")"
    [[ -z "$pat" || "${pat:0:1}" == "#" ]] && continue
    EXCLUDES+=("$pat")
  done < "$file"
  return 0
}

warn_duplicate_basenames() {
  local -A seen_names=()
  local src base
  for src in "$@"; do
    base="$(basename "$src")"
    if [[ -n "${seen_names[$base]:-}" ]]; then
      log_warn "Multiple sources share basename '$base' (${seen_names[$base]} and $src); entries may overlap in archive."
    else
      seen_names[$base]="$src"
    fi
  done
}

run_archive() {
  local format="$1"
  local target_file="$2"
  shift 2
  local -a sources=("$@")

  if (( ${#sources[@]} == 0 )); then
    log_error "run_archive called with no sources"
    return 1
  fi

  local tmp_file="${target_file}.tmp.$$"
  local log_target="${LOG_FILE:-/dev/null}"

  TEMP_ARCHIVE="$tmp_file"
  local status=0

  if [[ "$format" == "zip" ]]; then
    local -a zip_excl=()
    local pat
    for pat in "${AUTO_EXCLUDES[@]:-}" "${EXCLUDES[@]:-}"; do
      [[ -n "$pat" ]] && zip_excl+=("-x" "$pat" "*/$pat" "$pat/*" "*/$pat/*")
    done

    local src parent base
    for src in "${sources[@]}"; do
      if [[ "$src" == "/" ]]; then
        parent="/"
        base="."
      else
        parent="$(dirname "$src")"
        base="$(basename "$src")"
      fi
      if ( cd "$parent" && zip -r "$tmp_file" "$base" "${zip_excl[@]}" ) >> "$log_target" 2>&1; then
        status=0
      else
        status=$?
        break
      fi
    done
  else
    local -a tar_args=()
    local pat
    for pat in "${AUTO_EXCLUDES[@]:-}" "${EXCLUDES[@]:-}"; do
      [[ -n "$pat" ]] && tar_args+=("--exclude=$pat")
    done

    case "$format" in
      tar.gz) tar_args+=("-czf" "$tmp_file") ;;
      tar.xz) tar_args+=("-cJf" "$tmp_file") ;;
      tar.zst) tar_args+=("--zstd" "-cf" "$tmp_file") ;;
      tar) tar_args+=("-cf" "$tmp_file") ;;
      *)
        log_error "Unsupported format: $format"
        TEMP_ARCHIVE=""
        return 1
        ;;
    esac

    local src parent base
    for src in "${sources[@]}"; do
      if [[ "$src" == "/" ]]; then
        parent="/"
        base="."
      else
        parent="$(dirname "$src")"
        base="$(basename "$src")"
      fi
      tar_args+=("-C" "$parent" "$base")
    done

    if tar "${tar_args[@]}" >> "$log_target" 2>&1; then
      status=0
    else
      status=$?
    fi
  fi

  if (( status == 0 )) && [[ -s "$tmp_file" ]]; then
    mv -f "$tmp_file" "$target_file"
    TEMP_ARCHIVE=""
    return 0
  else
    (( status == 0 )) && status=1
    rm -f -- "$tmp_file"
    TEMP_ARCHIVE=""
    return "$status"
  fi
}

archive_extension_for() {
  case "$1" in
    tar.gz) printf 'tar.gz' ;;
    tar.xz) printf 'tar.xz' ;;
    tar.zst) printf 'tar.zst' ;;
    tar) printf 'tar' ;;
    zip) printf 'zip' ;;
  esac
}

infer_archive_format() {
  local file="$1"
  local name="${file%.enc}"
  case "${name,,}" in
    *.tar.gz|*.tgz) printf 'tar.gz' ;;
    *.tar.xz) printf 'tar.xz' ;;
    *.tar.zst) printf 'tar.zst' ;;
    *.tar) printf 'tar' ;;
    *.zip) printf 'zip' ;;
    *) return 1 ;;
  esac
}

compute_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then
    openssl dgst -sha256 "$file" | awk '{print $NF}'
  else
    log_error "No SHA-256 tool found (sha256sum, shasum, or openssl required)."
    return 1
  fi
}

write_checksum_file() {
  local archive="$1"
  local sum_file="${archive}.sha256"
  local digest
  digest="$(compute_sha256 "$archive")"
  (
    umask 027
    printf '%s  %s\n' "$digest" "$(basename "$archive")" > "$sum_file"
  )
  chmod 640 "$sum_file"
  log_info "Generated SHA-256 checksum: $sum_file"
}

verify_checksum_file() {
  local archive="$1"
  local sum_file="${archive}.sha256"
  if [[ ! -f "$sum_file" || ! -r "$sum_file" ]]; then
    log_error "Checksum file not found: $sum_file"
    return 1
  fi
  local expected actual
  expected="$(awk 'NR==1 {print $1}' "$sum_file")"
  actual="$(compute_sha256 "$archive")"
  if [[ -z "$expected" || "$expected" != "$actual" ]]; then
    log_error "Checksum mismatch for '$archive': expected '$expected', got '$actual'"
    return 1
  fi
  log_debug "SHA-256 checksum verified: $archive"
  return 0
}

read_passphrase_value() {
  if [[ -n "${PASSPHRASE_FILE:-}" ]]; then
    if [[ ! -f "$PASSPHRASE_FILE" || ! -r "$PASSPHRASE_FILE" || ! -s "$PASSPHRASE_FILE" ]]; then
      log_error "Passphrase file missing, unreadable, or empty: $PASSPHRASE_FILE"
      return 1
    fi
    local pass_val
    IFS= read -r pass_val < "$PASSPHRASE_FILE" || true
    pass_val="${pass_val%$'\r'}"
    if [[ -z "$pass_val" ]]; then
      log_error "Passphrase file contains an empty first line: $PASSPHRASE_FILE"
      return 1
    fi
    printf '%s' "$pass_val"
    return 0
  fi
  if [[ -n "${BACKUP_PASSPHRASE:-}" ]]; then
    printf '%s' "$BACKUP_PASSPHRASE"
    return 0
  fi
  log_error "Encryption/decryption requires --passphrase-file or BACKUP_PASSPHRASE."
  return 1
}

encrypt_file() {
  local src_file="$1"
  local dest_enc="$2"
  local pass_val
  pass_val="$(read_passphrase_value)"

  local tmp_enc="${dest_enc}.tmp.$$"
  TEMP_ARCHIVE="$tmp_enc"
  if _BACKUP_OPENSSL_PASS="$pass_val" openssl enc -aes-256-cbc -pbkdf2 -iter 100000 -salt -in "$src_file" -out "$tmp_enc" -pass env:_BACKUP_OPENSSL_PASS; then
    chmod 600 "$tmp_enc"
    mv -f "$tmp_enc" "$dest_enc"
    TEMP_ARCHIVE=""
    return 0
  else
    rm -f -- "$tmp_enc"
    TEMP_ARCHIVE=""
    log_error "Failed to encrypt archive '$src_file'."
    return 1
  fi
}

decrypt_file() {
  local enc_file="$1"
  local out_file="$2"
  local pass_val
  pass_val="$(read_passphrase_value)"

  if _BACKUP_OPENSSL_PASS="$pass_val" openssl enc -d -aes-256-cbc -pbkdf2 -iter 100000 -in "$enc_file" -out "$out_file" -pass env:_BACKUP_OPENSSL_PASS 2>/dev/null; then
    return 0
  else
    log_error "Failed to decrypt archive '$enc_file' (wrong passphrase or corrupt data)."
    return 1
  fi
}

list_archive_entries() {
  local archive="$1"
  local fmt="$2"
  case "$fmt" in
    tar.gz) tar -tzf "$archive" ;;
    tar.xz) tar -tJf "$archive" ;;
    tar.zst) tar --zstd -tf "$archive" ;;
    tar) tar -tf "$archive" ;;
    zip) unzip -Z1 "$archive" ;;
    *) return 1 ;;
  esac
}

check_archive_path_safety() {
  local archive="$1"
  local fmt="$2"
  local entry=""
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    if [[ "$entry" == /* ]] || [[ "$entry" =~ (^|/)\.\.(/|$) ]]; then
      log_error "Unsafe path traversal entry detected in archive: $entry"
      return 1
    fi
  done < <(list_archive_entries "$archive" "$fmt")
  return 0
}

verify_archive_integrity() {
  local archive="$1"
  if [[ ! -f "$archive" || ! -r "$archive" ]]; then
    log_error "Archive not found or unreadable: $archive"
    return 1
  fi

  if [[ -f "${archive}.sha256" ]]; then
    verify_checksum_file "$archive"
  fi

  local fmt
  if ! fmt="$(infer_archive_format "$archive")"; then
    log_error "Cannot determine archive format from filename: $archive"
    return 1
  fi

  local work_archive="$archive"
  local dec_tmp=""
  if [[ "$archive" == *.enc ]]; then
    dec_tmp="$(mktemp)"
    register_temp_file "$dec_tmp"
    decrypt_file "$archive" "$dec_tmp"
    work_archive="$dec_tmp"
  fi

  local ok=0
  case "$fmt" in
    tar.gz) tar -tzf "$work_archive" >/dev/null 2>&1 || ok=$? ;;
    tar.xz) tar -tJf "$work_archive" >/dev/null 2>&1 || ok=$? ;;
    tar.zst) tar --zstd -tf "$work_archive" >/dev/null 2>&1 || ok=$? ;;
    tar) tar -tf "$work_archive" >/dev/null 2>&1 || ok=$? ;;
    zip) unzip -t "$work_archive" >/dev/null 2>&1 || ok=$? ;;
  esac

  if [[ -n "$dec_tmp" && -e "$dec_tmp" ]]; then
    rm -f -- "$dec_tmp"
  fi

  if (( ok != 0 )); then
    log_error "Archive integrity check failed for '$archive'."
    return 1
  fi

  log_info "Archive integrity verified: $archive"
  return 0
}

restore_archive() {
  local archive="$1"
  local dest_dir="$2"

  verify_archive_integrity "$archive"

  local fmt
  fmt="$(infer_archive_format "$archive")"

  local work_archive="$archive"
  local dec_tmp=""
  if [[ "$archive" == *.enc ]]; then
    dec_tmp="$(mktemp)"
    register_temp_file "$dec_tmp"
    decrypt_file "$archive" "$dec_tmp"
    work_archive="$dec_tmp"
  fi

  check_archive_path_safety "$work_archive" "$fmt"

  if (( DRY_RUN == 1 )); then
    log_info "[DRY-RUN] Would restore '$archive' ($fmt) into '$dest_dir':"
    list_archive_entries "$work_archive" "$fmt"
    [[ -n "$dec_tmp" && -e "$dec_tmp" ]] && rm -f -- "$dec_tmp"
    return 0
  fi

  validate_dest_dir "$dest_dir"
  mkdir -p "$dest_dir"

  local status=0
  case "$fmt" in
    tar.gz) tar -xzf "$work_archive" -C "$dest_dir" || status=$? ;;
    tar.xz) tar -xJf "$work_archive" -C "$dest_dir" || status=$? ;;
    tar.zst) tar --zstd -xf "$work_archive" -C "$dest_dir" || status=$? ;;
    tar) tar -xf "$work_archive" -C "$dest_dir" || status=$? ;;
    zip) unzip -o -q "$work_archive" -d "$dest_dir" || status=$? ;;
  esac

  [[ -n "$dec_tmp" && -e "$dec_tmp" ]] && rm -f -- "$dec_tmp"

  if (( status != 0 )); then
    log_error "Failed to extract '$archive' into '$dest_dir'."
    return 1
  fi

  log_info "Archive restored successfully to: $dest_dir"
  return 0
}

get_file_mtime_epoch() {
  local file="$1"
  local mtime=""
  if mtime="$(stat -c '%Y' "$file" 2>/dev/null)" && [[ "$mtime" =~ ^[0-9]+$ ]]; then
    printf '%s' "$mtime"
    return 0
  fi
  if mtime="$(stat -f '%m' "$file" 2>/dev/null)" && [[ "$mtime" =~ ^[0-9]+$ ]]; then
    printf '%s' "$mtime"
    return 0
  fi
  return 1
}

prune_old_backups() {
  local backup_dir="$1"
  local retention_days="$2"
  local keep_min="${3:-3}"
  local dry_run="${4:-0}"
  local now_epoch="${5:-$(date +%s)}"

  if (( retention_days <= 0 )); then
    log_debug "Retention pruning disabled (RETENTION_DAYS=$retention_days)."
    return 0
  fi

  if [[ ! -d "$backup_dir" ]]; then
    log_error "Backup directory does not exist for retention pruning: $backup_dir"
    return 1
  fi

  local -a records=()
  local file
  while IFS= read -r -d '' file; do
    local mtime
    if mtime="$(get_file_mtime_epoch "$file")"; then
      records+=("${mtime}"$'\t'"${file}")
    fi
  done < <(find "$backup_dir" -maxdepth 1 -type f \( \
    -name "backup_*.tar.gz" -o -name "backup_*.tar.gz.enc" -o \
    -name "backup_*.tar" -o -name "backup_*.tar.enc" -o \
    -name "backup_*.tar.xz" -o -name "backup_*.tar.xz.enc" -o \
    -name "backup_*.tar.zst" -o -name "backup_*.tar.zst.enc" -o \
    -name "backup_*.zip" -o -name "backup_*.zip.enc" \
  \) -print0)

  if (( ${#records[@]} == 0 )); then
    log_info "No backup archives found to evaluate for retention."
    return 0
  fi

  local max_age_sec=$(( retention_days * 86400 ))
  local idx=0
  local pruned=0
  local line
  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    local mtime="${line%%$'\t'*}"
    local arc="${line#*$'\t'}"

    if (( idx < keep_min )); then
      log_debug "Keeping recent backup ($((idx + 1))/$keep_min protected): $arc"
      idx=$((idx + 1))
      continue
    fi
    idx=$((idx + 1))

    local age_sec=$(( now_epoch - mtime ))
    if (( age_sec >= max_age_sec )); then
      if (( dry_run == 1 )); then
        log_info "[DRY-RUN] Would prune expired backup: $arc"
        [[ -f "${arc}.sha256" ]] && log_info "[DRY-RUN] Would prune sidecar: ${arc}.sha256"
      else
        rm -f -- "$arc" "${arc}.sha256"
        log_info "Pruned expired backup: $arc"
      fi
      pruned=$((pruned + 1))
    fi
  done < <(printf '%s\n' "${records[@]}" | sort -t $'\t' -k1,1nr)

  log_info "Retention check complete: $pruned backup(s) pruned (kept at least $keep_min recent)."
  return 0
}

shell_quote() {
  local s="$1"
  printf "'%s'" "${s//\'/\'\\\'\'}"
}

derive_job_id() {
  local backup_dir="$1"
  local explicit_id="${2:-}"
  if [[ -n "$explicit_id" ]]; then
    if [[ ! "$explicit_id" =~ ^[A-Za-z0-9._-]+$ ]]; then
      log_error "Invalid --job-id '$explicit_id' (allowed: A-Z, a-z, 0-9, ., _, -)"
      return 1
    fi
    printf '%s' "$explicit_id"
    return 0
  fi

  local hash=""
  if command -v sha256sum >/dev/null 2>&1; then
    hash="$(printf '%s' "$backup_dir" | sha256sum | awk '{print substr($1, 1, 8)}')"
  elif command -v openssl >/dev/null 2>&1; then
    hash="$(printf '%s' "$backup_dir" | openssl dgst -sha256 | awk '{print substr($NF, 1, 8)}')"
  else
    hash="default"
  fi
  printf 'job_%s' "$hash"
}

build_cron_expr() {
  local interval="${1:-24}"
  local custom_expr="${2:-}"
  if [[ -n "$custom_expr" ]]; then
    local -a fields=()
    local old_ifs="$IFS"
    IFS=' '
    read -r -a fields <<< "$custom_expr"
    IFS="$old_ifs"
    if (( ${#fields[@]} != 5 )); then
      log_error "Invalid --cron expression '$custom_expr': expected exactly 5 fields."
      return 1
    fi
    printf '%s' "${fields[*]}"
    return 0
  fi

  if [[ ! "$interval" =~ ^[0-9]+$ ]] || (( interval < 1 || interval > 24 )); then
    log_error "Invalid backup interval '$interval' (expected 1-24)."
    return 1
  fi
  if (( interval == 24 )); then
    printf '0 0 * * *'
  else
    printf '0 */%s * * *' "$interval"
  fi
}

build_cron_command() {
  local self_path="$1"
  local cmd="/bin/bash $(shell_quote "$self_path") --non-interactive"

  if [[ -n "${CONFIG_FILE:-}" ]]; then
    cmd+=" --config $(shell_quote "$(canonicalize_path "$CONFIG_FILE")")"
  else
    local src
    for src in "${SOURCES[@]}"; do
      cmd+=" --source $(shell_quote "$src")"
    done
    cmd+=" --dest $(shell_quote "$BACKUP_DIR") --format $(shell_quote "$FORMAT")"
    cmd+=" --retention-days $(shell_quote "$RETENTION_DAYS") --keep-min $(shell_quote "$KEEP_MIN")"
    if (( ${#EXCLUDES[@]} > 0 )); then
      local pat
      for pat in "${EXCLUDES[@]}"; do
        [[ -n "$pat" ]] && cmd+=" --exclude $(shell_quote "$pat")"
      done
    fi
    if [[ -n "${EXCLUDE_FILE:-}" ]]; then
      cmd+=" --exclude-from $(shell_quote "$(canonicalize_path "$EXCLUDE_FILE")")"
    fi
    if (( ENCRYPT == 1 )); then
      cmd+=" --encrypt"
      if [[ -n "${PASSPHRASE_FILE:-}" ]]; then
        cmd+=" --passphrase-file $(shell_quote "$(canonicalize_path "$PASSPHRASE_FILE")")"
      fi
    fi
    (( VERIFY == 0 )) && cmd+=" --no-verify"
    (( SKIP_SPACE_CHECK == 1 )) && cmd+=" --skip-space-check"
  fi
  printf '%s' "$cmd"
}

install_cron_schedule() {
  local self_path="$1"
  local cron_expr="$2"
  local job_id="$3"

  if ! command -v crontab >/dev/null 2>&1; then
    log_warn "crontab not available; skipping cron scheduling."
    return 0
  fi

  local marker="# automated-backup-script:${job_id}"
  local cron_cmd
  cron_cmd="$(build_cron_command "$self_path")"
  local entry="${cron_expr} ${cron_cmd} ${marker}"

  if (( DRY_RUN == 1 )); then
    log_info "[DRY-RUN] Would install cron entry: $entry"
    return 0
  fi

  local existing=""
  existing="$(crontab -l 2>/dev/null || true)"
  local filtered=""
  if [[ -n "$existing" ]]; then
    filtered="$(printf '%s\n' "$existing" | grep -F -v -- "$marker" || true)"
  fi

  {
    [[ -n "$filtered" ]] && printf '%s\n' "$filtered"
    printf '%s\n' "$entry"
  } | crontab -
  log_info "Cron job scheduled ($job_id): $cron_expr"
}

list_cron_schedules() {
  if ! command -v crontab >/dev/null 2>&1; then
    log_error "crontab command not found."
    return 1
  fi
  local current=""
  current="$(crontab -l 2>/dev/null || true)"
  local matches=""
  matches="$(printf '%s\n' "$current" | grep -F -- "# automated-backup-script:" || true)"
  if [[ -z "$matches" ]]; then
    log_info "No automated-backup-script cron schedules found."
  else
    printf '%s\n' "$matches"
  fi
}

remove_cron_schedule() {
  local job_id="$1"
  if ! command -v crontab >/dev/null 2>&1; then
    log_error "crontab command not found."
    return 1
  fi
  local marker="# automated-backup-script:${job_id}"
  local current=""
  current="$(crontab -l 2>/dev/null || true)"
  if [[ -z "$current" ]] || ! printf '%s\n' "$current" | grep -F -q -- "$marker"; then
    log_warn "No managed cron schedule found for job '$job_id'."
    return 0
  fi
  local filtered=""
  filtered="$(printf '%s\n' "$current" | grep -F -v -- "$marker" || true)"
  if [[ -z "$filtered" ]]; then
    printf '' | crontab -
  else
    printf '%s\n' "$filtered" | crontab -
  fi
  log_info "Removed cron schedule for job '$job_id'."
}

main() {
  trap cleanup EXIT INT TERM

  parse_cli_args "$@"

  if (( LIST_SCHEDULES == 1 )); then
    list_cron_schedules
    return 0
  fi

  if (( UNSCHEDULE == 1 )); then
    local unsched_dir
    unsched_dir="$(canonicalize_path "${BACKUP_DIR:-$HOME/backup}")"
    local uid
    uid="$(derive_job_id "$unsched_dir" "$JOB_ID")"
    remove_cron_schedule "$uid"
    return 0
  fi

  if (( RETENTION_ONLY == 1 )); then
    local ret_dir
    ret_dir="$(canonicalize_path "${BACKUP_DIR:-$HOME/backup}")"
    prune_old_backups "$ret_dir" "$RETENTION_DAYS" "$KEEP_MIN" "$DRY_RUN"
    return 0
  fi

  if [[ -n "$VERIFY_TARGET" && -n "$RESTORE_TARGET" ]]; then
    log_error "Cannot specify both --verify and --restore in the same invocation."
    exit 1
  fi

  if [[ -n "$VERIFY_TARGET" ]]; then
    verify_archive_integrity "$(canonicalize_path "$VERIFY_TARGET")"
    return 0
  fi

  if [[ -n "$RESTORE_TARGET" ]]; then
    local target_dir="${RESTORE_DIR:-.}"
    restore_archive "$(canonicalize_path "$RESTORE_TARGET")" "$(canonicalize_path "$target_dir")"
    return 0
  fi

  local is_tty=0
  if [[ -t 0 || "${BACKUP_FORCE_WIZARD:-0}" == "1" ]]; then
    is_tty=1
  fi

  if (( ${#SOURCES[@]} == 0 )) || [[ -z "$BACKUP_DIR" ]]; then
    if (( NON_INTERACTIVE == 1 )); then
      if (( ${#SOURCES[@]} == 0 )); then
        log_error "No backup source specified. Use --source or --config."
        exit 1
      fi
      BACKUP_DIR="${BACKUP_DIR:-$HOME/backup}"
    elif (( is_tty == 1 )); then
      prompt_interactive_wizard
    else
      if (( ${#SOURCES[@]} == 0 )); then
        log_error "No backup source specified in non-TTY environment. Use --source or --config."
        exit 1
      fi
      BACKUP_DIR="${BACKUP_DIR:-$HOME/backup}"
    fi
  fi

  BACKUP_DIR="$(canonicalize_path "${BACKUP_DIR:-$HOME/backup}")"

  local -a canonical_sources=()
  local src
  for src in "${SOURCES[@]}"; do
    canonical_sources+=("$(canonicalize_path "$src")")
  done
  SOURCES=("${canonical_sources[@]}")

  for src in "${SOURCES[@]}"; do
    validate_source_path "$src"
  done

  validate_dest_dir "$BACKUP_DIR"
  if [[ -n "$EXCLUDE_FILE" ]]; then
    load_exclude_file "$EXCLUDE_FILE"
  fi
  warn_duplicate_basenames "${SOURCES[@]}"
  check_self_inclusion "$BACKUP_DIR" "${SOURCES[@]}"
  check_dependencies "$FORMAT"
  check_disk_space "$BACKUP_DIR" "${SOURCES[@]}"
  if (( SCHEDULE == 1 )); then
    build_cron_expr "${BACKUP_INTERVAL:-24}" "$CRON_EXPR" >/dev/null
    derive_job_id "$BACKUP_DIR" "$JOB_ID" >/dev/null
  fi

  if (( QUIET == 0 )); then
    echo "======================================================"
    echo "Backup Sources:     ${SOURCES[*]}"
    echo "Backup Destination: $BACKUP_DIR"
    echo "Backup Format:      $FORMAT"
    echo "Retention:          ${RETENTION_DAYS} day(s) (keep min: ${KEEP_MIN})"
    if (( SCHEDULE == 1 )); then
      echo "Cron Interval:      Every ${BACKUP_INTERVAL:-24} hour(s)"
    fi
    (( DRY_RUN == 1 )) && echo "Mode:               DRY-RUN (no changes will be made)"
    echo "======================================================"
  fi

  if (( AUTO_YES == 0 && NON_INTERACTIVE == 0 && is_tty == 1 )); then
    local confirm=""
    read -r -p "Proceed with these settings? (y/n): " confirm
    confirm="${confirm,,}"
    if [[ "$confirm" != "y" && "$confirm" != "yes" ]]; then
      log_warn "Backup cancelled by user."
      exit 0
    fi
  fi

  local timestamp
  timestamp="$(date +"%Y-%m-%d_%H-%M-%S")"
  local ext
  ext="$(archive_extension_for "$FORMAT")"
  local backup_file="$BACKUP_DIR/backup_${timestamp}.${ext}"
  local final_file="$backup_file"
  (( ENCRYPT == 1 )) && final_file="${backup_file}.enc"

  if (( DRY_RUN == 1 )); then
    log_info "[DRY-RUN] Would create backup archive: $final_file"
    log_info "[DRY-RUN] Would back up sources: ${SOURCES[*]}"
    (( VERIFY == 1 )) && log_info "[DRY-RUN] Would verify archive integrity and generate SHA-256 checksum"
    (( ENCRYPT == 1 )) && log_info "[DRY-RUN] Would encrypt archive with OpenSSL AES-256-CBC"
    if (( SCHEDULE == 1 )); then
      local dry_expr dry_job
      dry_expr="$(build_cron_expr "${BACKUP_INTERVAL:-24}" "$CRON_EXPR")"
      dry_job="$(derive_job_id "$BACKUP_DIR" "$JOB_ID")"
      local self_path
      self_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
      install_cron_schedule "$self_path" "$dry_expr" "$dry_job"
    fi
    if (( RETENTION_DAYS > 0 )) && [[ -d "$BACKUP_DIR" ]]; then
      prune_old_backups "$BACKUP_DIR" "$RETENTION_DAYS" "$KEEP_MIN" 1
    elif (( RETENTION_DAYS > 0 )); then
      log_info "[DRY-RUN] Would prune backups older than $RETENTION_DAYS day(s) (keeping min $KEEP_MIN)"
    fi
    return 0
  fi

  if (( ENCRYPT == 1 )); then
    read_passphrase_value >/dev/null
  fi

  mkdir -p "$BACKUP_DIR"
  acquire_lock "$BACKUP_DIR"
  init_log_file "$BACKUP_DIR/backup_log.txt"
  log_info "----------------------------------------"
  log_info "Backup started (version $SCRIPT_VERSION)"
  log_info "Sources: ${SOURCES[*]}"
  log_info "Destination: $BACKUP_DIR"
  log_info "Format: $FORMAT"

  if run_archive "$FORMAT" "$backup_file" "${SOURCES[@]}"; then
    if (( ENCRYPT == 1 )); then
      register_temp_file "$backup_file"
    fi
    if (( VERIFY == 1 )); then
      verify_archive_integrity "$backup_file"
    fi
    if (( ENCRYPT == 1 )); then
      encrypt_file "$backup_file" "$final_file"
      rm -f -- "$backup_file"
      backup_file="$final_file"
      log_info "Archive encrypted: $backup_file"
    fi
    write_checksum_file "$backup_file"
    local backup_size
    backup_size="$(du -sh "$backup_file" | awk '{print $1}')"
    log_info "Backup completed successfully: $backup_file"
    log_info "Backup Size: $backup_size"
    log_info "Backup Duration: $SECONDS seconds"
  else
    log_error "Backup failed for sources: ${SOURCES[*]}"
    exit 1
  fi

  if (( SCHEDULE == 1 )); then
    local self_path cron_expr job_id
    self_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    cron_expr="$(build_cron_expr "${BACKUP_INTERVAL:-24}" "$CRON_EXPR")"
    job_id="$(derive_job_id "$BACKUP_DIR" "$JOB_ID")"
    install_cron_schedule "$self_path" "$cron_expr" "$job_id"
  fi

  prune_old_backups "$BACKUP_DIR" "$RETENTION_DAYS" "$KEEP_MIN" 0
  log_info "----------------------------------------"

  if (( QUIET == 0 )); then
    echo "Backup log saved at: $LOG_FILE"
    echo "Last 10 log entries:"
    tail -n 10 "$LOG_FILE"
  fi
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
