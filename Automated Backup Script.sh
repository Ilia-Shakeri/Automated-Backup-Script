#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "Warning: 'Automated Backup Script.sh' is deprecated; use '$SCRIPT_DIR/backup.sh' instead." >&2
exec "$SCRIPT_DIR/backup.sh" "$@"
