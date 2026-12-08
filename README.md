# Automated Backup Script

A defensive, production-oriented Bash CLI and automation script for creating, scheduling, and managing directory and file backups.

## Features
- **Dual-Mode Operation**: Run with CLI flags (`--non-interactive`), a `key=value` config file (`--config`), or the interactive setup wizard.
- **Defensive Execution**: Runs with `set -Eeuo pipefail`, `EXIT`/`INT`/`TERM` cleanup traps, and pre-run dependency checks.
- **Path Safety & Self-Exclusion**: Canonicalizes paths, safely expands `~`, handles spaces in filenames, verifies read/write permissions, and automatically excludes `BACKUP_DIR` when nested inside a source directory.
- **Pre-Flight Space & Concurrency Guards**: Checks available destination disk space (`df` vs `du`, overridable with `--skip-space-check`) and prevents overlapping runs using `flock` (with atomic `mkdir` fallback).
- **Flexible Multi-Source Archiving**: Supports backing up multiple `--source` paths into `tar.gz`, `tar`, `tar.xz`, `tar.zst`, and `zip` with `--exclude` and `--exclude-from` patterns and atomic temp-file writes.
- **Integrity Verification & Restore**: Automatically generates `.sha256` sidecar checksums, verifies archives (`--verify`), and restores safely (`--restore --to`) with path-traversal protection.
- **Optional Encryption**: Supports AES-256-CBC PBKDF2 archive encryption (`--encrypt` with `--passphrase-file` or `BACKUP_PASSPHRASE`).
- **Dry-Run Mode**: Preview backup actions safely with `-n` / `--dry-run`.
- **Secure Logging & Rotation**: ISO-8601 structured logs with `0640` permissions, symlink protection, and automatic size-based rotation.
- **Automated Non-Interactive Scheduling**: Installs idempotent, properly quoted `cron` entries (`--schedule`, `--interval`, `--cron`, `--list-schedules`, `--unschedule`) tagged with job IDs.
- **Safe Retention Cleanup**: Runs only after successful backups, enforces `--keep-min` recent backups, and removes expired `.sha256` sidecars cleanly (`--retention-days`, `--retention-only`).

## Prerequisites
- **Linux/Unix Bash Environment** (`bash`, `tar`, `du`, `df`, `awk`, `find`, `wc`, `tail`).
- **Compression Tools**: `gzip` (for `tar.gz`), `xz` (for `tar.xz`), `zstd` (for `tar.zst`), `zip` (for `zip`).
- **Optional Tools**: `flock` (falls back to `mkdir` locking if absent), `cron` (for automated scheduling), `shellcheck` (for static linting).
- **Root Access**: Only required when backing up protected system directories (`/etc`, `/var`, `/root`, etc.).

## Installation & Usage
1. Clone this repository and make `backup.sh` executable:
   ```bash
   git clone https://github.com/Ilia-Shakeri/Automated-Backup-Script.git
   cd Automated-Backup-Script
   chmod +x backup.sh
   ```
2. Run interactively or with CLI flags:
   ```bash
   # Interactive setup wizard
   ./backup.sh

   # Non-interactive backup
   ./backup.sh -s ~/Documents -d ~/backup -f tar.gz -y

   # Dry-run from config file
   ./backup.sh -c examples/backup.conf.example -y --dry-run
   ```
   > **Note:** `Automated Backup Script.sh` is kept as a deprecated compatibility wrapper that forwards to `backup.sh`.

See `backup.sh --help` and [examples/backup.conf.example](examples/backup.conf.example) for all options.

## Testing
Run the test suite on Linux/WSL/Git Bash:
```bash
bash tests/run_tests.sh
```

## Changelog
See [CHANGELOG.md](CHANGELOG.md) for the step-by-step upgrade progress.
