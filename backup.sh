#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

SECONDS=0

# Runtime defaults (overridable in later steps via CLI/config)
LOG_FILE=""
MAX_LOG_BYTES="${BACKUP_MAX_LOG_BYTES:-5242880}"
LOG_ROTATE_COUNT="${BACKUP_LOG_ROTATE_COUNT:-3}"
TEMP_ARCHIVE=""
declare -a TEMP_FILES=()

# System directories that typically require elevated privileges to read completely
SYSTEM_PATHS=("/etc" "/var" "/root" "/usr" "/boot" "/bin" "/sbin")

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
  else
    printf '%s\n' "$line"
  fi

  if [[ -n "${LOG_FILE:-}" && -f "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
    printf '%s\n' "$line" >> "$LOG_FILE"
  fi
}

log_info() {
  write_log_line "INFO" "$1"
}

log_warn() {
  write_log_line "WARN" "$1"
}

log_error() {
  write_log_line "ERROR" "$1"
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

  if (( exit_code != 0 )); then
    # Use direct stderr + log write to avoid masking errors inside trap
    local msg="[$(timestamp_iso)] [ERROR] Backup script aborted with exit code $exit_code"
    printf '%s\n' "$msg" >&2
    if [[ -n "${LOG_FILE:-}" && -f "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
      printf '%s\n' "$msg" >> "$LOG_FILE" || true
    fi
  fi

  return "$exit_code"
}

check_dependencies() {
  local format="${1:-tar}"
  local -a required_cmds=("tar" "gzip" "du" "df" "awk" "find" "date" "wc" "tail")
  local -a missing=()

  if [[ "$format" == "zip" ]]; then
    required_cmds+=("zip")
  fi

  local cmd
  for cmd in "${required_cmds[@]}"; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing+=("$cmd")
    fi
  done

  if (( ${#missing[@]} > 0 )); then
    log_error "Missing required dependencies: ${missing[*]}"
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

run_archive() {
  local format="$1"
  local src_dir="$2"
  local target_file="$3"
  local tmp_file="${target_file}.tmp.$$"

  TEMP_ARCHIVE="$tmp_file"
  local status=0

  if [[ "$format" == "tar" ]]; then
    if tar -czf "$tmp_file" -C "$(dirname "$src_dir")" "$(basename "$src_dir")" >> "$LOG_FILE" 2>&1; then
      mv -f "$tmp_file" "$target_file"
      TEMP_ARCHIVE=""
      status=0
    else
      status=$?
      rm -f -- "$tmp_file"
      TEMP_ARCHIVE=""
    fi
  elif [[ "$format" == "zip" ]]; then
    if zip -r "$tmp_file" "$src_dir" >> "$LOG_FILE" 2>&1; then
      mv -f "$tmp_file" "$target_file"
      TEMP_ARCHIVE=""
      status=0
    else
      status=$?
      rm -f -- "$tmp_file"
      TEMP_ARCHIVE=""
    fi
  else
    log_error "Unsupported format: $format"
    TEMP_ARCHIVE=""
    return 1
  fi

  return "$status"
}

main() {
  trap cleanup EXIT INT TERM

  echo "Welcome To Automated Backup Script"

  local default_src="/home/$(whoami)"
  local src_dir=""
  while true; do
    read -r -p "Enter the directory/file to backup (Enter for $default_src): " src_dir
    src_dir="${src_dir:-$default_src}"

    if [[ -z "$src_dir" ]]; then
      log_error "Input cannot be empty. Please enter a valid path."
    elif [[ ! -e "$src_dir" ]]; then
      log_error "The file or directory does not exist: $src_dir. Try again."
    else
      check_system_paths "$src_dir"
      break
    fi
  done

  local default_backup="$HOME/backup"
  local backup_dir=""
  while true; do
    read -r -p "Enter the backup destination (Enter for $default_backup): " backup_dir
    backup_dir="${backup_dir:-$default_backup}"
    if [[ -e "$backup_dir" && ! -d "$backup_dir" ]]; then
      log_error "The backup destination exists but is not a directory. Try again."
    elif [[ ! -e "$backup_dir" ]]; then
      if ! mkdir -p "$backup_dir"; then
        log_error "Failed to create backup directory: $backup_dir"
        exit 1
      fi
      break
    else
      break
    fi
  done

  local format=""
  while true; do
    read -r -p "Choose backup format (tar or zip) [Enter for tar]: " format
    format="${format:-tar}"
    format="${format,,}"

    if [[ "$format" == "tar" || "$format" == "zip" ]]; then
      break
    else
      log_error "Invalid format '$format'! Please enter 'tar' or 'zip'."
    fi
  done

  check_dependencies "$format"

  local backup_interval=""
  while true; do
    read -r -p "How often should the backup run? (in hours, 1-24, Default: 24): " backup_interval
    backup_interval="${backup_interval:-24}"

    if [[ "$backup_interval" =~ ^[0-9]+$ ]] && (( backup_interval >= 1 && backup_interval <= 24 )); then
      break
    else
      log_error "Please enter a valid number between 1 and 24."
    fi
  done

  echo "======================================================"
  echo "Backup Source:      $src_dir"
  echo "Backup Destination: $backup_dir"
  echo "Backup Format:      $format"
  echo "Backup Interval:    Every $backup_interval hour(s)"
  echo "======================================================"

  local confirm=""
  read -r -p "Proceed with these settings? (y/n): " confirm
  confirm="${confirm,,}"
  if [[ "$confirm" != "y" && "$confirm" != "yes" ]]; then
    log_warn "Backup cancelled by user."
    exit 0
  fi

  init_log_file "$backup_dir/backup_log.txt"
  log_info "----------------------------------------"
  log_info "Backup started"
  log_info "Source Directory: $src_dir"
  log_info "Backup Destination: $backup_dir"
  log_info "Backup Format: $format"

  local timestamp
  timestamp="$(date +"%Y-%m-%d_%H-%M-%S")"
  local backup_file=""
  if [[ "$format" == "tar" ]]; then
    backup_file="$backup_dir/backup_${timestamp}.tar.gz"
  else
    backup_file="$backup_dir/backup_${timestamp}.zip"
  fi

  if run_archive "$format" "$src_dir" "$backup_file"; then
    local backup_size
    backup_size="$(du -sh "$backup_file" | awk '{print $1}')"
    log_info "Backup completed successfully: $backup_file"
    log_info "Backup Size: $backup_size"
    log_info "Backup Duration: $SECONDS seconds"
  else
    log_error "Backup failed for source '$src_dir'"
    exit 1
  fi

  if command -v crontab >/dev/null 2>&1; then
    local self_path
    self_path="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
    local cron_expr="0 */$backup_interval * * *"
    if (( backup_interval == 24 )); then
      cron_expr="0 0 * * *"
    fi
    (crontab -l 2>/dev/null || true; printf '%s /bin/bash "%s"\n' "$cron_expr" "$self_path") | crontab -
    log_info "Cron job scheduled: $cron_expr"
  else
    log_warn "crontab not available; skipping cron scheduling."
  fi

  find "$backup_dir" -type f \( -name "backup_*.tar.gz" -o -name "backup_*.zip" \) -mtime +7 -delete
  log_info "Backups older than 7 days have been cleaned up."
  log_info "----------------------------------------"

  echo "Backup log saved at: $LOG_FILE"
  echo "Last 10 log entries:"
  tail -n 10 "$LOG_FILE"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
