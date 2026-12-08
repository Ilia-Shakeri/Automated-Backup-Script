# Automated Backup Script

A Bash script designed to automate backup management for directories and files, with configurable formats, scheduling, logging, and retention cleanup.

## Features
- **Flexible Backup Options**: Supports `tar` (`.tar.gz`) and `zip` archive formats.
- **Automated Scheduling**: Schedules recurring backups via `cron`.
- **Logging**: Records backup execution details in `backup_log.txt`.
- **Retention Cleanup**: Cleans up backups older than 7 days.
- **Interactive Setup**: Guides users through source, destination, format, and interval selection.

## Prerequisites
- **Linux/Unix Bash Environment** (`bash`, `tar`, `gzip`, `zip`, `cron`).
- **Root Access** (only when backing up protected system directories).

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
Run the baseline syntax and wrapper tests on Linux/WSL:
```bash
bash tests/run_tests.sh
```

## Changelog
See [CHANGELOG.md](CHANGELOG.md) for the step-by-step upgrade progress.
