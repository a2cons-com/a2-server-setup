#!/usr/bin/env bash
# Nightly maintenance in one place: database backup, audit log
# retention, then files left by unfinished moves between households.
# Installed via bi-inventory-daily-tasks.service/.timer (see
# deploy/README.md); systemd sets the working directory to backend/ first.
#
# Each task runs even if an earlier one failed, but the script's exit code
# says whether ANYTHING failed, so the oneshot unit shows as failed.
set -uo pipefail

PYTHON="${PYTHON:-.venv/bin/python}"
status=0

echo "=== $(date -Iseconds) -- Database backup ==="
"$PYTHON" manage.py backup_database || status=1

echo "=== $(date -Iseconds) -- Audit log retention ==="
"$PYTHON" manage.py purge_audit_log || status=1

echo "=== $(date -Iseconds) -- Unused files from moves ==="
"$PYTHON" manage.py purge_staged_files || status=1

exit "$status"
