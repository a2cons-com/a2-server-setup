#!/usr/bin/env bash
# Copies the files install.sh puts on a new server from the two apps'
# deploy/ folders (sibling checkouts in ~/Devel) into files/, and notes
# which commit they came from. Run on the Mac whenever those files
# change, then commit and push this repo. Never copies a secret: only
# unit files, Apache site examples, a2-switch and pgBackRest examples.
set -euo pipefail
cd "$(dirname "$0")"
A2_SRC=../a2cons-contracts/deploy
BI_SRC=../bi-inventory/deploy
[ -d "$A2_SRC" ] && [ -d "$BI_SRC" ] || { echo "needs ../a2cons-contracts and ../bi-inventory next to this repo" >&2; exit 1; }

mkdir -p files/a2contracts/pgbackrest files/bi-inventory
for f in a2-switch a2-switch.conf.example apache-a2contracts.conf.example \
	a2contracts-gunicorn.service a2contracts-celery-worker.service a2contracts-celery-beat.service \
	a2contracts-mcp.service a2contracts-worker.service a2contracts-daily-tasks.service a2contracts-daily-tasks.timer daily-tasks.sh; do
	cp "$A2_SRC/$f" "files/a2contracts/$f"
done
for f in 'pgbackrest-backup@.service' pgbackrest-full.timer pgbackrest-diff.timer pgbackrest.conf.example; do
	cp "$A2_SRC/pgbackrest/$f" "files/a2contracts/pgbackrest/$f"
done
for f in apache-bi-inventory.conf.example bi-inventory-gunicorn.service bi-inventory-mcp.service \
	bi-inventory-hourly-tasks.service bi-inventory-hourly-tasks.timer \
	bi-inventory-daily-tasks.service bi-inventory-daily-tasks.timer daily-tasks.sh; do
	cp "$BI_SRC/$f" "files/bi-inventory/$f"
done
printf 'files from a2cons-contracts %s and bi-inventory %s\n' \
	"$(git -C "$A2_SRC/.." describe --always --tags)" "$(git -C "$BI_SRC/.." describe --always --tags)" >files/SYNCED.txt
cat files/SYNCED.txt
git status --short files
