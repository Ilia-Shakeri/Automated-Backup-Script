# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Step 7 - Safe Retention Policy & Non-Interactive Cron Scheduling
- Replaced naive `find -mtime` cleanup with `prune_old_backups`, running only after successful backups, preserving at least `--keep-min` newest backups, removing matching `.sha256` sidecars, and supporting `--retention-only` + `--dry-run`.
- Fixed cron scheduling to always emit non-interactive, POSIX-quoted commands (`--non-interactive`) tagged with `# automated-backup-script:<job_id>` for idempotent updates and deduplication.
- Added `--cron`, `--job-id`, `--list-schedules`, and `--unschedule` options with pre-flight validation.
- Expanded `tests/run_tests.sh` with retention protection, failure-preservation, mocked `crontab` idempotency/quoting/unschedule, and invalid cron tests.

### Step 6 - Integrity Verification, Checksums, Restore Mode & Optional Encryption
- Added portable SHA-256 checksum generation (`<archive>.sha256`) and automatic post-backup archive verification (`--no-verify` to opt out).
- Added standalone `--verify <archive>` mode validating checksums and archive structure.
- Added `--restore <archive> --to <dir>` mode with `--dry-run` support and pre-extraction path-traversal (`/` and `..`) protection.
- Added optional OpenSSL AES-256-CBC PBKDF2 encryption (`--encrypt` with `--passphrase-file` or `BACKUP_PASSPHRASE`, never via CLI argv) and fail-fast passphrase validation.
- Expanded `tests/run_tests.sh` with checksum, tamper-detection, restore round-trip, path-traversal blocking, and encrypted backup/restore tests.

### Step 5 - Multi-Source Atomic Archiving Engine & Exclusions
- Upgraded `run_archive` to support multiple `--source` paths cleanly without polluting the caller's working directory (`tar -C` and subshell `cd` for `zip`).
- Added `--exclude-from` file loader (`load_exclude_file`) supporting comments and uniform exclusions across `tar*` and `zip`.
- Added duplicate source basename warnings (`warn_duplicate_basenames`) and non-empty archive verification before atomic `mv`.
- Expanded `tests/run_tests.sh` with multi-source, `--exclude`, `--exclude-from`, `tar`, and `tar.xz` tests.

### Step 4 - Path Canonicalization, Self-Exclusion, Permissions, Disk Space & Locking
- Added `expand_tilde`, `canonicalize_path`, `is_subpath`, and `nearest_existing_ancestor` for safe handling of `~`, spaces, relative paths, and trailing slashes.
- Added self-inclusion protection (`check_self_inclusion`) that rejects `dest == src` and auto-excludes `BACKUP_DIR` when nested inside a source directory.
- Added real filesystem read/write/traverse checks (`validate_source_path`, `validate_dest_dir`).
- Added destination free-space pre-flight validation (`check_disk_space` / `--skip-space-check`).
- Added concurrency locking (`acquire_lock` / `release_lock`) using `flock` with portable atomic `mkdir` + stale PID recovery fallback.
- Expanded `tests/run_tests.sh` with path canonicalization, space-in-path, nested destination exclusion, disk-space math, and lock-contention tests.

### Step 3 - Dual-Mode CLI, Interactive Wizard & Safe Config File Support
- Added full CLI flag parsing (`--source`, `--dest`, `--format`, `--interval`, `--schedule`, `--retention-days`, `--keep-min`, `--exclude`, `--exclude-from`, `--config`, `--dry-run`, `--yes`, `--non-interactive`, `--verbose`, `--quiet`, `--help`, `--version`).
- Added safe `key=value` config file parser (`load_config_file`) that rejects unknown keys and never executes arbitrary shell code, with `CLI > Config > Defaults` precedence.
- Added [examples/backup.conf.example](examples/backup.conf.example).
- Preserved interactive wizard when invoked without required flags in TTY mode and added `--dry-run` preview mode.
- Expanded `tests/run_tests.sh` with CLI, config parser, injection-safety, dry-run, and interactive wizard tests.

### Step 2 - Defensive Bash Foundations, Secure Logging & Cleanup Traps
- Enabled strict mode (`set -Eeuo pipefail`, `IFS=$'\n\t'`) in `backup.sh` and removed unconditional `clear`.
- Added structured ISO-8601 logging (`log_info`, `log_warn`, `log_error`) separating stdout and stderr.
- Fixed world-writable log security bug (`chmod 666` -> `0640`), added symlink rejection, and added automatic log rotation (`rotate_log_if_needed`).
- Added `trap cleanup EXIT INT TERM` to remove partial archives and temporary files on interruption or failure.
- Fixed the broken `$?` check so archiver failures are accurately detected and reported instead of masked by `echo`.
- Added startup dependency validation (`check_dependencies`) and fixed prompt/default mismatches (`$HOME/backup`, interval `1-24` default `24`, `y/yes` confirmation, and typos).
- Expanded `tests/run_tests.sh` with unit and failure-mode tests for permissions, symlinks, rotation, dependencies, archiver failure, traps, and path boundaries.

### Step 1 - Repo Hygiene, Line Endings & Clean Entrypoint
- Added `.gitattributes` and `.editorconfig` enforcing LF line endings for shell scripts and CI files.
- Added `.gitignore` and `Makefile` (`lint` and `test` targets).
- Renamed the primary script entrypoint to `backup.sh` and converted `Automated Backup Script.sh` into a backward-compatible deprecation wrapper.
- Added baseline test runner `tests/run_tests.sh` checking LF line endings, `bash -n` syntax, and wrapper delegation.
- Fixed `README.md` unclosed code block and mismatched script filename.
