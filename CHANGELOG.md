# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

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
