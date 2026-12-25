#!/usr/bin/env bash
# a2-server-setup: prepares a fresh Ubuntu 26.04 server as the STANDBY for
# A2 Contracts and BI Inventory (a2cons-contracts deploy/README.md 5h, 7g C,
# 7h; 2026-12-25). One command, with sudo from your own account, in tmux, on the new server:
#
#     sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/a2cons-com/a2-server-setup/main/install.sh)"
#
# One run before the deploys is all it takes; the deploys start the
# services. Run it again any time to check everything (it changes nothing
# then, except turning on timers a server set up before 2026-12-25 lacks).
#
# Secrets come from ~/a2-secrets of the user running sudo (or
# A2_SECRETS=<folder>), copied over by you; see README.md. This repo is public and holds no secrets. The
# files it installs (units, Apache sites, a2-switch) are copies of the
# apps' deploy/ folders, fetched from this repo with curl. The app code
# arrives only through each app's GitHub deploy, never by a clone.
#
# Every step checks whether it is already done, so running it again after
# a fix carries on where it stopped. The one step that replaces data --
# making this server's Postgres the standby of home's -- only ever runs on
# a cluster that holds no app database, and keeps the old data folder
# (main.before-standby).
set -euo pipefail

MODE="${1:-auto}"
# The secrets folder: ~/a2-secrets of whoever ran sudo, or A2_SECRETS.
SUDO_HOME=$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)
SECRETS="${A2_SECRETS:-${SUDO_HOME:-/root}/a2-secrets}"
REPO_TARBALL=https://codeload.github.com/a2cons-com/a2-server-setup/tar.gz/refs/heads/main
ULTRAHDR_TARBALL=https://codeload.github.com/google/libultrahdr/tar.gz/refs/tags/v2.0.2
COMMAND='sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/a2cons-com/a2-server-setup/main/install.sh)"'
KIT=/root/a2-server-setup-files
A2=/usr/data/a2contracts
BI=/usr/data/bi-inventory
PGV=18
PGDATA=/var/lib/postgresql/18/main
PGCONF=/etc/postgresql/18/main

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
warn() { printf '\033[33m   ! %s\033[0m\n' "$*"; }
die()  { printf '\n\033[31mSTOPPED: %s\033[0m\n' "$*" >&2; exit 1; }

# --- the files it installs (this repo's files/, by curl) -----------------------

fetch_files() {
	say 'Fetching the files to install (this public repo, by curl)'
	command -v curl >/dev/null || { apt-get update -q && apt-get install -y -q curl ca-certificates; }
	rm -rf /root/a2-server-setup-files
	mkdir -p "$KIT"
	curl -fsSL "$REPO_TARBALL" | tar -xz -C "$KIT" --strip-components=1
	[ -f "$KIT/files/a2contracts/a2-switch" ] || die 'the downloaded files are incomplete'
	info "$(cat "$KIT/files/SYNCED.txt" 2>/dev/null || echo 'files fetched')"
}

# --- settings ------------------------------------------------------------------

load_settings() {
	[ -d "$SECRETS" ] || die "no secrets folder at $SECRETS: copy yours there first (README.md), or run with sudo A2_SECRETS=<folder>"
	SECRETS=$(cd "$SECRETS" && pwd)
	[ -f "$SECRETS/server.conf" ] || die "$SECRETS/server.conf is missing (README.md lists what goes in the folder)"
	# shellcheck disable=SC1091
	. "$SECRETS/server.conf"
	: "${SERVER_NAME:?server.conf: SERVER_NAME is not set}"
	# The server's own IPv4, from its network interface, unless given.
	if [ -z "${PUBLIC_IP:-}" ]; then
		PUBLIC_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
		case "$PUBLIC_IP" in
			''|10.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*) die 'could not tell this server'"'"'s public IPv4 (it is behind NAT): set PUBLIC_IP in server.conf' ;;
		esac
	fi
	: "${DEPLOY_USER:?server.conf: DEPLOY_USER is not set}"
	SSH_PORT="${SSH_PORT:-22}"
	TIMEZONE="${TIMEZONE:-America/New_York}"
	case "$SERVER_NAME" in home) die 'SERVER_NAME must not be "home": that is the other server' ;; esac
}

env_value() { # env_value <file> <NAME>
	sed -n "s/^$2=//p" "$1" | tail -n 1 | sed -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/"
}

as_user() { # as_user <command...>: runs in the deploy user's own session
	runuser -u "$DEPLOY_USER" -- env XDG_RUNTIME_DIR="/run/user/$(id -u "$DEPLOY_USER")" "$@"
}

user_systemctl() { as_user systemctl --user "$@"; }

manage() { # manage <app root> <args...>
	as_user bash -c 'cd "$1/backend" && shift && exec .venv/bin/python manage.py "$@"' _ "$@"
}

# --- checks before anything changes -------------------------------------------------

preflight() {
	say 'Checking before changing anything'
	[ "$(id -u)" = 0 ] || die 'run it with sudo'
	. /etc/os-release
	[ "${ID:-}" = ubuntu ] && [ "${VERSION_ID:-}" = 26.04 ] || die "this is ${PRETTY_NAME:-unknown}; the script is for Ubuntu 26.04 (same as home)"
	[ "$(uname -m)" = x86_64 ] || die "this is $(uname -m); the standby needs the same CPU type as home (x86_64)"
	pgrep -x tmux >/dev/null || warn 'tmux is not running: the database copy takes minutes and stops if the connection drops (tmux new -s setup, then run it there)'

	local f
	for f in a2contracts.env bi-inventory.env pgbackrest.conf cloudflare-a2cons.ini cloudflare-busterinn.ini deploy_authorized_keys; do
		[ -s "$SECRETS/$f" ] || die "$SECRETS/$f is missing or empty"
	done
	local role
	[ -n "$(env_value "$SECRETS/a2contracts.env" DATABASE_URL)" ] || die 'a2contracts.env has no DATABASE_URL'
	[ -n "$(env_value "$SECRETS/bi-inventory.env" DATABASE_URL)" ] || die 'bi-inventory.env has no DATABASE_URL'
	role=$(env_value "$SECRETS/a2contracts.env" SERVER_ROLE)
	[ "$role" = standby ] || die "a2contracts.env has SERVER_ROLE=${role:-(unset)}; set SERVER_ROLE=standby (this server starts as the standby)"
	# Key files named in the .env files must be in the secrets folder.
	local name path
	for name in APNS_KEY_PATH VAPID_PRIVATE_KEY_PATH FCM_SERVICE_ACCOUNT_PATH; do
		path=$(env_value "$SECRETS/a2contracts.env" "$name")
		[ -z "$path" ] || [ -s "$SECRETS/a2contracts-secrets/$(basename "$path")" ] || die "a2contracts.env $name names $(basename "$path"), which is not in $SECRETS/a2contracts-secrets/"
	done
	path=$(env_value "$SECRETS/bi-inventory.env" APNS_KEY_PATH)
	if [ -n "$path" ] && [ ! -s "$path" ] && [ ! -s "$SECRETS/a2contracts-secrets/$(basename "$path")" ] && [ ! -s "$SECRETS/bi-inventory-secrets/$(basename "$path")" ]; then
		die "bi-inventory.env APNS_KEY_PATH names $(basename "$path"), which is in neither a2contracts-secrets/ nor bi-inventory-secrets/"
	fi
	grep -q '^repo1-cipher-pass=' "$SECRETS/pgbackrest.conf" || die 'pgbackrest.conf has no repo1-cipher-pass: copy home'"'"'s /etc/pgbackrest/pgbackrest.conf as it is'
	info "server: $SERVER_NAME ($PUBLIC_IP), deploy user $DEPLOY_USER, SSH port $SSH_PORT, time zone $TIMEZONE"
	if [ -n "${DNS_NAME:-}" ]; then
		getent ahostsv4 "$DNS_NAME" | grep -q "^$PUBLIC_IP " || warn "$DNS_NAME does not resolve to $PUBLIC_IP (yet)"
		info "a2-switch will point the sites at CNAME $DNS_NAME (its A and AAAA)"
	else
		info "a2-switch will point the sites at A $PUBLIC_IP (no IPv6: set DNS_NAME for that)"
	fi
}

# --- setup steps ------------------------------------------------------------------

step_packages() {
	say 'Time zone and packages (Ubuntu only)'
	timedatectl set-timezone "$TIMEZONE"
	export DEBIAN_FRONTEND=noninteractive
	apt-get update -q
	apt-get install -y -q \
		apache2 certbot python3-certbot-apache python3-certbot-dns-cloudflare \
		postgresql-$PGV postgresql-client-$PGV pgbackrest redis-server \
		python3 python3-venv python3-dev build-essential libpq-dev \
		rsync gnupg rclone ffmpeg libvips42t64 libheif1 nodejs npm \
		cmake libjpeg-dev ufw tmux curl ca-certificates
	info "python $(python3 -V 2>&1 | cut -d' ' -f2), node $(node --version), $(pgbackrest version)"
	case "$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')" in
		3.1[4-9]) ;;
		*) die 'the app needs Python 3.14 or newer' ;;
	esac
	local node_major
	node_major=$(node --version | sed 's/^v\([0-9]*\).*/\1/')
	[ "$node_major" -ge 20 ] || warn "Node $node_major: 3D conversion needs 20 or newer"
}

step_ultrahdr() {
	say 'HDR photo tool (ultrahdr_app, built from Google'"'"'s public source)'
	if command -v ultrahdr_app >/dev/null; then info 'already installed'; return; fi
	local src=/root/a2-server-setup-build/libultrahdr
	rm -rf /root/a2-server-setup-build
	mkdir -p "$src"
	curl -fsSL "$ULTRAHDR_TARBALL" | tar -xz -C "$src" --strip-components=1
	if cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release -DUHDR_BUILD_EXAMPLES=1 -DUHDR_ENABLE_HEIF=0 >/root/a2-server-setup-build/ultrahdr.log 2>&1 \
		&& cmake --build "$src/build" -j "$(nproc)" >>/root/a2-server-setup-build/ultrahdr.log 2>&1 \
		&& cmake --install "$src/build" >>/root/a2-server-setup-build/ultrahdr.log 2>&1; then
		ldconfig
		info "$(ultrahdr_app 2>&1 | head -1)"
	else
		warn 'the build failed (/root/a2-server-setup-build/ultrahdr.log); photos stay SDR until it is fixed, nothing else is affected'
	fi
}

step_data_folder() {
	say '/usr/data writable'
	mkdir -p /srv/data
	if mkdir -p /usr/data 2>/dev/null && touch /usr/data/.a2-write-test 2>/dev/null; then
		rm -f /usr/data/.a2-write-test
		info 'writable'
		return
	fi
	# Newer systemd can make /usr read-only (deploy/README.md 1): keep the
	# data in /srv/data and bind-mount it at /usr/data.
	mount -o remount,rw /usr
	mkdir -p /usr/data
	mount -o remount,ro /usr
	grep -q '^/srv/data /usr/data ' /etc/fstab || echo '/srv/data /usr/data none bind 0 0' >>/etc/fstab
	systemctl daemon-reload
	mountpoint -q /usr/data || mount /usr/data
	touch /usr/data/.a2-write-test && rm -f /usr/data/.a2-write-test || die '/usr/data is still not writable'
	info 'bind-mounted /srv/data at /usr/data'
}

step_swap() {
	say "Swap (${SWAP_GB:-4} GB safety net; SWAP_GB=0 in server.conf for none)"
	if [ "${SWAP_GB:-4}" = 0 ]; then info 'skipped'; return; fi
	if swapon --show=NAME --noheadings | grep -q .; then info 'already on'; return; fi
	# Some virtual servers don't allow a swap file: then go on without one.
	if fallocate -l "${SWAP_GB:-4}G" /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile; then
		grep -q '^/swapfile ' /etc/fstab || echo '/swapfile none swap sw 0 0' >>/etc/fstab
		info 'on'
	else
		swapoff /swapfile 2>/dev/null || true
		rm -f /swapfile
		warn 'this server does not allow a swap file; going on without one'
	fi
}

step_user() {
	say "Deploy user $DEPLOY_USER"
	id "$DEPLOY_USER" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash "$DEPLOY_USER"
	local home uid
	home=$(getent passwd "$DEPLOY_USER" | cut -d: -f6)
	uid=$(id -u "$DEPLOY_USER")
	[ "$uid" -ge 1000 ] || die "$DEPLOY_USER has uid $uid; systemd --user needs a normal account (uid 1000 or more)"
	install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 700 "$home/.ssh"
	install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 600 "$SECRETS/deploy_authorized_keys" "$home/.ssh/authorized_keys"
	loginctl enable-linger "$DEPLOY_USER"
	local i
	for i in $(seq 1 20); do [ -S "/run/user/$uid/bus" ] && break; sleep 1; done
	[ -S "/run/user/$uid/bus" ] || die "the user session for $DEPLOY_USER did not start (loginctl user-status $DEPLOY_USER)"
	info "uid $uid, key installed, lingering"
}

step_firewall() {
	say 'SSH port and firewall'
	if [ "$SSH_PORT" != 22 ]; then
		printf 'Port 22\nPort %s\n' "$SSH_PORT" >/etc/ssh/sshd_config.d/a2-port.conf
		sshd -t
		systemctl daemon-reload
		if systemctl is-enabled --quiet ssh.socket 2>/dev/null; then systemctl restart ssh.socket; else systemctl restart ssh; fi
		info "sshd listens on 22 and $SSH_PORT (drop 22 later from /etc/ssh/sshd_config.d/a2-port.conf once $SSH_PORT works)"
	fi
	ufw allow 22/tcp >/dev/null
	ufw allow "$SSH_PORT/tcp" >/dev/null
	ufw allow 80/tcp >/dev/null
	ufw allow 443/tcp >/dev/null
	ufw --force enable >/dev/null
	info "open: 22, $SSH_PORT, 80, 443"
}

step_folders() {
	say 'App folders, .env files and key files'
	install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 755 $A2 $A2/frontend $A2/backend $A2/deploy $BI $BI/backend $BI/deploy $BI/webapp
	install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 700 $A2/.secrets
	install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 600 "$SECRETS/a2contracts.env" $A2/backend/.env
	install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 600 "$SECRETS/bi-inventory.env" $BI/backend/.env
	local f dir
	for dir in "$SECRETS/a2contracts-secrets" "$SECRETS/bi-inventory-secrets"; do
		[ -d "$dir" ] || continue
		for f in "$dir"/*; do
			[ -f "$f" ] && install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 600 "$f" "$A2/.secrets/$(basename "$f")"
		done
	done
	# BI's key path may point elsewhere: put the file where its .env says.
	local path
	path=$(env_value $BI/backend/.env APNS_KEY_PATH)
	if [ -n "$path" ] && [ ! -s "$path" ]; then
		install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 700 "$(dirname "$path")"
		install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 600 "$A2/.secrets/$(basename "$path")" "$path"
	fi
	# The nightly dumps' folders (DB_BACKUP_DIR in each .env): only used
	# on the primary, but a switch must find them ready.
	local app_env backup_dir
	for app_env in $A2/backend/.env $BI/backend/.env; do
		backup_dir=$(env_value "$app_env" DB_BACKUP_DIR)
		case "$backup_dir" in
			'') ;;
			/usr/data/*|/srv/*|/var/backups/*) [ -d "$backup_dir" ] || install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 750 "$backup_dir" ;;
			*) [ -d "$backup_dir" ] || warn "$app_env: DB_BACKUP_DIR $backup_dir does not exist here (a NAS mount?); make it, writable by $DEPLOY_USER" ;;
		esac
	done
	# The deploy folders, so the units, daily-tasks.sh and a2-switch's
	# own comparison have their files before the first deploy (which
	# replaces them with the same files).
	rsync -a --chown="$DEPLOY_USER:$DEPLOY_USER" "$KIT/files/a2contracts/" $A2/deploy/
	rsync -a --chown="$DEPLOY_USER:$DEPLOY_USER" "$KIT/files/bi-inventory/" $BI/deploy/
	info "$A2 and $BI ready for the deploy"
}

step_redis() {
	say 'Redis'
	systemctl enable --now redis-server >/dev/null 2>&1
	redis-cli ping | grep -q PONG || die 'Redis does not answer'
	info 'running (localhost only)'
}

in_recovery() {
	[ "$(runuser -u postgres -- psql -tAc 'SELECT pg_is_in_recovery()' 2>/dev/null)" = t ]
}

step_postgres_standby() {
	say 'Postgres: the standby of home (pgBackRest, from the bucket)'
	install -d -o postgres -g postgres -m 750 /var/spool/pgbackrest /var/log/pgbackrest
	install -d -o postgres -g postgres -m 751 /var/lib/pgbackrest
	install -d -m 755 /etc/pgbackrest
	install -o root -g postgres -m 640 "$SECRETS/pgbackrest.conf" /etc/pgbackrest/pgbackrest.conf

	# Memory and disk settings (home's own settings are not needed:
	# the minimums a standby must meet are set from the backup below).
	install -d -o postgres -g postgres "$PGCONF/conf.d"
	cat >"$PGCONF/conf.d/memory.conf" <<-'EOF'
	# a2-server-setup: a 32 GB server shared with the apps and up to four
	# heavy-job workers (~3 GB each at most), so Postgres reserves little;
	# the rest is the OS file cache.
	shared_buffers = 4GB
	effective_cache_size = 12GB
	work_mem = 32MB
	maintenance_work_mem = 1GB
	EOF
	cat >"$PGCONF/conf.d/tuning.conf" <<-'EOF'
	# SSD disks, and fewer, larger checkpoints (2026-12-25).
	random_page_cost = 1.1
	effective_io_concurrency = 200
	max_wal_size = 4GB
	EOF
	chown postgres:postgres "$PGCONF/conf.d/memory.conf" "$PGCONF/conf.d/tuning.conf"

	if in_recovery; then
		info "already a standby; last change replayed $(runuser -u postgres -- psql -tAc "SELECT date_trunc('second', now() - pg_last_xact_replay_timestamp())") ago"
		return
	fi
	runuser -u postgres -- pgbackrest --stanza=apps info || die 'pgBackRest cannot read home'"'"'s backups from the bucket: check pgbackrest.conf (it must be home'"'"'s, byte for byte)'
	runuser -u postgres -- pgbackrest --stanza=apps --output=json info | python3 -c '
import json, sys
s = json.load(sys.stdin)[0]
if s["status"]["code"] != 0 or not s.get("backup"):
    sys.exit("no usable backup in the bucket: " + s["status"]["message"])
' || die 'home has no usable full backup in the bucket yet'

	# A cluster with app data in it is never replaced here.
	local has_apps
	has_apps=$(runuser -u postgres -- psql -tAc "SELECT count(*) FROM pg_database WHERE datname IN ('a2contracts','bi_inventory')" 2>/dev/null || echo 0)
	[ "${has_apps:-0}" = 0 ] || die 'this Postgres already holds an app database and is not a standby; not replacing it (see deploy/README.md 7g C by hand)'

	info 'replacing the empty cluster with home'"'"'s (keeps it as main.before-standby); about 10 minutes, quiet until done'
	systemctl stop postgresql@$PGV-main
	if [ -e "$PGDATA.before-standby" ]; then
		die "$PGDATA.before-standby already exists from an earlier try; look at it, remove it by hand, and run the command again"
	fi
	mv "$PGDATA" "$PGDATA.before-standby"
	install -d -o postgres -g postgres -m 700 "$PGDATA"
	runuser -u postgres -- pgbackrest --stanza=apps --type=standby restore

	# A standby refuses to start with any of these lower than the primary's.
	{
		echo '# a2-server-setup: at least the primary'"'"'s (pg_controldata of the restored copy).'
		/usr/lib/postgresql/$PGV/bin/pg_controldata "$PGDATA" | python3 -c '
import re, sys
names = {"max_connections setting": "max_connections", "max_worker_processes setting": "max_worker_processes",
         "max_wal_senders setting": "max_wal_senders", "max_prepared_xacts setting": "max_prepared_transactions",
         "max_locks_per_xact setting": "max_locks_per_transaction"}
for line in sys.stdin:
    key, _, value = line.partition(":")
    if key.strip() in names:
        print(f"{names[key.strip()]} = {value.strip()}")
'
	} >"$PGCONF/conf.d/standby-minimums.conf"
	chown postgres:postgres "$PGCONF/conf.d/standby-minimums.conf"
	systemctl start postgresql@$PGV-main
	local i
	for i in $(seq 1 60); do in_recovery && break; sleep 2; done
	in_recovery || die "Postgres did not come up as a standby: journalctl -u postgresql@$PGV-main -n 30"
	info 'standby running; it catches up with home over the next minutes'
	info "once it has followed for a day: rm -r $PGDATA.before-standby"
}

step_apache() {
	say 'Certificates and Apache'
	install -d -m 755 /etc/letsencrypt
	install -m 600 "$SECRETS/cloudflare-a2cons.ini" /etc/letsencrypt/cloudflare-a2cons.ini
	install -m 600 "$SECRETS/cloudflare-busterinn.ini" /etc/letsencrypt/cloudflare-busterinn.ini
	if [ ! -s /etc/letsencrypt/live/contracts.a2cons.com/fullchain.pem ]; then
		certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
			--dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cloudflare-a2cons.ini \
			--dns-cloudflare-propagation-seconds 30 -d contracts.a2cons.com
	fi
	if [ ! -s /etc/letsencrypt/live/inventory.busterinn.com/fullchain.pem ]; then
		certbot certonly --non-interactive --agree-tos --register-unsafely-without-email \
			--dns-cloudflare --dns-cloudflare-credentials /etc/letsencrypt/cloudflare-busterinn.ini \
			--dns-cloudflare-propagation-seconds 30 -d inventory.busterinn.com -d i.busterinn.com
	fi
	info 'certificates: contracts.a2cons.com, inventory.busterinn.com + i.busterinn.com (renewed by certbot.timer)'
	install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
	printf '#!/bin/sh\nsystemctl reload apache2\n' >/etc/letsencrypt/renewal-hooks/deploy/reload-apache.sh
	chmod 755 /etc/letsencrypt/renewal-hooks/deploy/reload-apache.sh
	if [ ! -s /etc/letsencrypt/options-ssl-apache.conf ]; then
		local opts
		opts=$(find /usr/lib/python3/dist-packages/certbot_apache -name 'current-options-ssl-apache.conf' 2>/dev/null | head -1)
		[ -n "$opts" ] || die 'certbot'"'"'s options-ssl-apache.conf was not found (python3-certbot-apache)'
		install -m 644 "$opts" /etc/letsencrypt/options-ssl-apache.conf
	fi

	a2dismod -q mpm_prefork >/dev/null 2>&1 || true
	a2enmod -q mpm_event ssl http2 proxy proxy_http rewrite headers deflate alias dir >/dev/null
	install -m 644 "$KIT/files/a2contracts/apache-a2contracts.conf.example" /etc/apache2/sites-available/a2contracts.conf
	install -m 644 "$KIT/files/bi-inventory/apache-bi-inventory.conf.example" /etc/apache2/sites-available/bi-inventory.conf
	a2dissite -q 000-default >/dev/null 2>&1 || true
	a2ensite -q a2contracts bi-inventory >/dev/null
	apachectl configtest
	systemctl restart apache2
	info 'Apache: both sites on 443 (DNS still points at home until a switch)'
}

step_switch_tools() {
	say 'a2-switch and the backup service (timers stay off on a standby)'
	install -m 755 "$KIT/files/a2contracts/a2-switch" /usr/local/sbin/a2-switch
	if [ ! -s /etc/a2-switch.conf ]; then
		# A host name with both A and AAAA (DNS_NAME) carries IPv6 too:
		# a2-switch writes one record per name, so an A alone would drop it.
		local dns_type=A dns_target=$PUBLIC_IP
		if [ -n "${DNS_NAME:-}" ]; then dns_type=CNAME; dns_target=$DNS_NAME; fi
		sed -e "s/^name = .*/name = $SERVER_NAME/" -e "s/^dns_type = .*/dns_type = $dns_type/" -e "s/^dns_target = .*/dns_target = $dns_target/" \
			"$KIT/files/a2contracts/a2-switch.conf.example" >/etc/a2-switch.conf
		chmod 600 /etc/a2-switch.conf
	fi
	install -m 644 "$KIT/files/a2contracts/pgbackrest/pgbackrest-backup@.service" "$KIT/files/a2contracts/pgbackrest/pgbackrest-full.timer" \
		"$KIT/files/a2contracts/pgbackrest/pgbackrest-diff.timer" /etc/systemd/system/
	systemctl daemon-reload
	info "/etc/a2-switch.conf: $(sed -n -e 's/^name = /name /p' -e 's/^dns_type = /DNS /p' -e 's/^dns_target = //p' /etc/a2-switch.conf | paste -sd' ' -)"
}

step_units() {
	say "The apps' services (systemd --user of $DEPLOY_USER)"
	local home dir
	home=$(getent passwd "$DEPLOY_USER" | cut -d: -f6)
	dir="$home/.config/systemd/user"
	install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$home/.config" "$dir"
	local f
	for f in a2contracts-gunicorn.service a2contracts-celery-worker.service a2contracts-celery-beat.service a2contracts-mcp.service \
		a2contracts-daily-tasks.service a2contracts-daily-tasks.timer; do
		install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 644 "$KIT/files/a2contracts/$f" "$dir/$f"
	done
	for f in bi-inventory-gunicorn.service bi-inventory-mcp.service bi-inventory-hourly-tasks.service bi-inventory-hourly-tasks.timer \
		bi-inventory-daily-tasks.service bi-inventory-daily-tasks.timer; do
		install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 644 "$KIT/files/bi-inventory/$f" "$dir/$f"
	done
	# One gunicorn process per core, 3 threads each (the unit's 5 x 4 is
	# home's): Python threads share a core per process.
	if [ ! -s "$home/.config/a2contracts-gunicorn.env" ]; then
		echo "GUNICORN_CMD_ARGS=--workers $(nproc) --threads 3" >"$home/.config/a2contracts-gunicorn.env"
		chown "$DEPLOY_USER:$DEPLOY_USER" "$home/.config/a2contracts-gunicorn.env"
	fi
	user_systemctl daemon-reload
	# Enabled now, started by the first deploy (it restarts them). The
	# timers go on too: until the code is there a run just fails and the
	# next one tries again, so no second pass is needed for them.
	# BI's gunicorn and MCP run only on the primary: a2-switch turns them on.
	user_systemctl enable a2contracts-gunicorn a2contracts-celery-worker a2contracts-celery-beat a2contracts-mcp >/dev/null 2>&1
	user_systemctl enable --now a2contracts-daily-tasks.timer bi-inventory-hourly-tasks.timer bi-inventory-daily-tasks.timer >/dev/null 2>&1
	info 'A2 Contracts: gunicorn, Celery worker, Celery Beat (empty schedule on a standby), MCP -- enabled'
	info "BI Inventory: units installed; gunicorn and MCP stay off on a standby"
}

step_worker() {
	say 'Heavy-job worker (photos, 3D, plan exports; HEAVY_JOBS=workers)'
	local home dir env
	home=$(getent passwd "$DEPLOY_USER" | cut -d: -f6)
	dir="$home/.config/systemd/user"
	env="$home/.config/a2contracts-worker.env"
	if [ ! -s "$SECRETS/a2contracts-worker.env" ]; then
		warn 'no worker: a2contracts-worker.env is not in the secrets folder. On the primary (home), as the app user:'
		warn "  cd $A2/backend && .venv/bin/python manage.py create_worker_token $SERVER_NAME"
		warn '  then put  A2_WORKER_TOKEN=<the token>  in a2contracts-worker.env in the secrets folder and run this again'
		return
	fi
	grep -q '^A2_WORKER_TOKEN=.' "$SECRETS/a2contracts-worker.env" || die 'a2contracts-worker.env has no A2_WORKER_TOKEN=...'
	install -d -o "$DEPLOY_USER" -g "$DEPLOY_USER" "$home/.config" "$dir"
	{
		grep -q '^A2_WORKER_URL=' "$SECRETS/a2contracts-worker.env" || echo 'A2_WORKER_URL=https://contracts.a2cons.com'
		cat "$SECRETS/a2contracts-worker.env"
	} >"$env"
	chown "$DEPLOY_USER:$DEPLOY_USER" "$env"
	chmod 600 "$env"
	install -o "$DEPLOY_USER" -g "$DEPLOY_USER" -m 644 "$KIT/files/a2contracts/a2contracts-worker.service" "$dir/a2contracts-worker.service"
	user_systemctl daemon-reload
	user_systemctl enable a2contracts-worker >/dev/null 2>&1
	# It connects to contracts.a2cons.com, so it works for whichever server
	# is primary: home's jobs today, this server's after a switch.
	if deployed; then
		user_systemctl restart a2contracts-worker
		info 'installed and running (it takes jobs from whichever server is primary)'
	else
		info 'installed; the deploy starts it'
	fi
}

next_steps() {
	local host="$PUBLIC_IP"
	[ "$SSH_PORT" = 22 ] || host="$PUBLIC_IP:$SSH_PORT"
	say 'Setup done. Next, on GitHub (both repos):'
	cat <<-EOF
	   1. a2cons-contracts: Settings > Secrets and variables > Actions > Variables >
	      DEPLOYMENT_HOST: add ,$host
	      (if home's DEPLOYMENT_PORT secret is not $SSH_PORT, the :$SSH_PORT is needed)
	   2. bi-inventory: the same, its own DEPLOYMENT_HOST.
	   3. Re-run the latest deploy in both (Actions > the last run > Re-run all jobs).
	      On this server A2 Contracts skips migrate (standby) and starts its services.
	   That's all: the deploys start the services. To check everything
	   afterwards, run the same command again (it only checks then).
	EOF
}

# --- after the deploys ---------------------------------------------------------------

finish() {
	say 'Checking the deploys reached this server'
	[ -x $A2/backend/.venv/bin/python ] && [ -f $A2/backend/manage.py ] || die 'A2 Contracts code is not here yet: run its deploy first'
	[ -x $BI/backend/.venv/bin/python ] && [ -f $BI/backend/manage.py ] || die 'BI Inventory code is not here yet: run its deploy first'
	info 'both apps deployed'
	say 'Timers'
	user_systemctl enable --now a2contracts-daily-tasks.timer bi-inventory-hourly-tasks.timer bi-inventory-daily-tasks.timer >/dev/null 2>&1
	info 'A2 daily tasks (only pull_backups on a standby), BI hourly + daily (skip themselves on a standby)'
	check
}

check() {
	say 'Services'
	local u bad=0
	local units="a2contracts-gunicorn a2contracts-celery-worker a2contracts-celery-beat a2contracts-mcp"
	if user_systemctl is-enabled --quiet a2contracts-worker 2>/dev/null; then units="$units a2contracts-worker"; else warn 'no heavy-job worker on this server (a2contracts-worker.env in the secrets folder, README)'; fi
	for u in $units; do
		if user_systemctl is-active --quiet "$u"; then info "$u: running"; else warn "$u: NOT running (journalctl --user -u $u -n 30, as $DEPLOY_USER)"; bad=1; fi
	done
	for u in a2contracts-daily-tasks.timer bi-inventory-hourly-tasks.timer bi-inventory-daily-tasks.timer; do
		info "$u: $(user_systemctl is-active "$u" 2>/dev/null || true)"
	done
	say 'Database'
	if in_recovery; then
		info "standby; last change replayed $(runuser -u postgres -- psql -tAc "SELECT date_trunc('second', now() - pg_last_xact_replay_timestamp())") ago"
	else
		warn 'Postgres is NOT a standby'; bad=1
	fi
	say 'The site, locally'
	local code
	code=$(curl -sk -o /dev/null -w '%{http_code}' --resolve contracts.a2cons.com:443:127.0.0.1 https://contracts.a2cons.com/api/version/ || true)
	if [ "$code" = 200 ]; then info "A2 Contracts answers ($code)"; else warn "A2 Contracts answered $code"; bad=1; fi
	if [ -f $A2/backend/manage.py ]; then
		say 'A2 Contracts settings and switch readiness'
		manage $A2 check_required_settings || bad=1
		manage $A2 transition_check || bad=1
	fi
	say 'a2-switch status'
	a2-switch status || bad=1
	if [ "$bad" = 0 ]; then
		say 'All good. This server is the standby; a2-switch moves the primary here when you want.'
	else
		say 'Some checks above need a look (marked !).'
	fi
}

# --- main -------------------------------------------------------------------------

deployed() { [ -f $A2/backend/manage.py ] && [ -x $A2/backend/.venv/bin/python ] && [ -f $BI/backend/manage.py ] && [ -x $BI/backend/.venv/bin/python ]; }

user_timers_on() { user_systemctl is-enabled --quiet a2contracts-daily-tasks.timer; }

if [ "$MODE" = auto ]; then
	[ "$(id -u)" = 0 ] || die 'run it with sudo'
	load_settings
	if ! deployed; then MODE=setup
	elif ! user_timers_on 2>/dev/null; then MODE=finish
	else MODE=check
	fi
fi

case "$MODE" in
	setup)
		load_settings
		preflight
		fetch_files
		step_packages
		step_data_folder
		step_swap
		step_user
		step_firewall
		step_folders
		step_redis
		step_postgres_standby
		step_apache
		step_switch_tools
		step_units
		step_ultrahdr
		step_worker
		next_steps
		;;
	finish|check)
		[ "$(id -u)" = 0 ] || die 'run it with sudo'
		load_settings
		if [ -s "$SECRETS/a2contracts-worker.env" ] && ! user_systemctl is-enabled --quiet a2contracts-worker 2>/dev/null; then
			fetch_files
			step_worker
		fi
		if [ "$MODE" = finish ]; then finish; else check; fi
		;;
	*) usage ;;
esac
exit 0
