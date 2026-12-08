# Automated Backup Script

A defensive, production-oriented Bash script for automating directory and file backups with strict error handling, secure logging, atomic archiving, scheduling, and retention management.

## Features
- **Defensive Execution**: Runs with `set -Eeuo pipefail`, `EXIT`/`INT`/`TERM` cleanup traps, and pre-run dependency checks.
- **Flexible Backup Options**: Supports `tar` (`.tar.gz`) and `zip` archive formats with atomic temp-file writes.
- **Secure Logging & Rotation**: ISO-8601 structured logs with `0640` permissions, symlink protection, and automatic size-based rotation.
- **Automated Scheduling**: Schedules recurring backups via `cron` (with validated `1–24` hour intervals).
- **Retention Cleanup**: Cleans up backups older than 7 days.
- **Interactive Setup**: Guides users through source, destination, format, and interval selection.

## Prerequisites
- **Linux/Unix Bash Environment** (`bash`, `tar`, `gzip`, `du`, `df`, `awk`, `find`, `wc`, `tail`).
- **Optional Tools**: `zip` (for zip backups), `cron` (for automated scheduling), `shellcheck` (for static linting).
- **Root Access**: Only required when backing up protected system directories (`/etc`, `/var`, `/root`, etc.).

## Installation & Usage
1. Clone this repository and enter the directory:
   ```bash
   git clone https://github.com/Ilia-Shakeri/Automated-Backup-Script.git
   cd Automated-Backup-Script
   chmod +x backup.sh
   ./backup.sh
   ```
   > **Note:** `Automated Backup Script.sh` is kept as a deprecated compatibility wrapper that forwards to `backup.sh`.

## Testing
Run the test suite on Linux/WSL:
```bash
bash tests/run_tests.sh
```

## Changelog
See [CHANGELOG.md](CHANGELOG.md) for the step-by-step upgrade progress.
