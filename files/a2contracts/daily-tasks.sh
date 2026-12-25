#!/usr/bin/env bash
# The SILENT maintenance that runs once a day at midnight, in one place, so
# there's one "did today's maintenance actually happen" story instead of
# one systemd unit per task (database backup, audit log retention,
# job-document prune). Nothing here generates a notification -- anything
# that does runs from morning-checks.sh at 7:30am Eastern instead (moved
# 2026-09-16; the owner: "with push notifications, i cannot afford any
# notifications to be sent out at midnight"). Installed via
# a2contracts-daily-tasks.service/.timer (see deploy/README.md) —
# systemd sets the working directory to backend/ before running this, so
# the relative $PYTHON default below resolves correctly.
#
# The QuickBooks import and AHJ permit/inspection sync used to run from
# here too, but moved to their own separately-scheduled timers 2026-09-13
# (the owner wanted QBO import around 8am Eastern and the AHJ sync twice a
# day around 7am/7pm Eastern, not lumped in with the rest of this script's
# midnight run) — see a2contracts-qbo-daily-import.timer/
# a2contracts-ahj-sync.timer and deploy/README.md's own section on each.
#
# $PYTHON defaults to the venv interpreter the systemd deploy actually uses
# — override it (e.g. `PYTHON=python`) for a environment with no venv at
# all, like the Docker skeleton's own cron service (see docker/README.md),
# which installs dependencies straight into the image's system Python
# instead. Same script, same daily-task list, either deployment model.
PYTHON="${PYTHON:-.venv/bin/python}"
#
# Each task runs even if an earlier one failed — a job-document prune
# hiccup shouldn't skip that day's backup, and vice versa — but this
# script's own exit code reflects whether ANYTHING failed, so systemd/
# journalctl still surfaces it (a oneshot unit is reported as failed if its
# ExecStart exits non-zero).
#
# The job-document prune below only ENQUEUES (see its own management
# command's docstring) — the real work happens on the
# a2contracts-celery-worker service, not in this script's own process, so
# a stuck prune doesn't block this timer. Requires that worker (and Redis)
# to actually be running — see deploy/README.md's own Redis/Celery
# sections. Backup and audit-log retention are the only two genuinely
# local, bounded DB operations left running inline here.
set -uo pipefail

status=0

# Only the primary server runs these (SERVER_ROLE, accounts/server_role.py,
# 2026-11-18): a standby backing up its own copy or mirroring its folders
# off-site would overwrite the real backups. Exit 0: skipping is correct.
# Exit 3 = standby. Anything else non-zero (broken settings, no venv) is
# NOT taken as standby: the tasks below then run and fail loudly.
"$PYTHON" manage.py server_role --is-primary
role_check=$?
if [ "$role_check" = 3 ]; then
	echo "=== $(date -Iseconds) — This server is a standby (SERVER_ROLE): the primary's tasks skipped ==="
	# A standby's own job: the home copy of the primary's buckets (files
	# and database backups), when BACKUP_PULL_* say where (2026-11-19).
	# Unconfigured = a note, exit 0.
	echo "=== $(date -Iseconds) — Home copy of the primary (pull_backups) ==="
	"$PYTHON" manage.py pull_backups
	exit $?
fi

echo "=== $(date -Iseconds) — Database backup ==="
"$PYTHON" manage.py backup_database || status=1

echo "=== $(date -Iseconds) — Server config snapshot ==="
"$(dirname "$0")/snapshot-server-config.sh" || status=1

echo "=== $(date -Iseconds) — Off-site copy of photos, plans and files ==="
"$PYTHON" manage.py sync_files_offsite || status=1

echo "=== $(date -Iseconds) — Home copy of the files bucket and backups (pull_backups) ==="
# Only where BACKUP_PULL_* are set: the home server while it is primary
# with FILE_STORAGE=s3 (new files are only in the bucket), and as a
# standby (above). Unconfigured = a note, exit 0.
"$PYTHON" manage.py pull_backups || status=1

echo "=== $(date -Iseconds) — Audit log retention ==="
"$PYTHON" manage.py truncate_audit_log || status=1

echo "=== $(date -Iseconds) — Job document prune (enqueue) ==="
"$PYTHON" manage.py prune_job_documents || status=1

exit "$status"
