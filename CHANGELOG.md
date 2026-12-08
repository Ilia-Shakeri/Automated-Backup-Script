# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

### Step 1 - Repo Hygiene, Line Endings & Clean Entrypoint
- Added `.gitattributes` and `.editorconfig` enforcing LF line endings for shell scripts and CI files.
- Added `.gitignore` and `Makefile` (`lint` and `test` targets).
- Renamed the primary script entrypoint to `backup.sh` and converted `Automated Backup Script.sh` into a backward-compatible deprecation wrapper.
- Added baseline test runner `tests/run_tests.sh` checking LF line endings, `bash -n` syntax, and wrapper delegation.
- Fixed `README.md` unclosed code block and mismatched script filename.
