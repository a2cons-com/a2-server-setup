# a2-server-setup

Sets up a fresh **Ubuntu 26.04** server as the **standby** for A2 Contracts
and BI Inventory: the same layout as home, its Postgres following home's
(pgBackRest, from the bucket), ready for `a2-switch` to move the primary
there. One command, run with sudo from your own account on the new server:

```sh
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/a2cons-com/a2-server-setup/main/install.sh)"
```

This repo is public and holds **no secrets**: only the script and copies
of the apps' unit files, Apache sites and `a2-switch` (`files/`). The
apps' code is never cloned: it arrives through each app's GitHub deploy.

## 1. The secrets folder (from the password manager)

Copy this folder to your own home folder on the server as `~/a2-secrets`
(for example `scp -r a2-secrets <you>@<IP>:`, then `chmod 700 ~/a2-secrets`).
The script, run with sudo, reads it from there (`sudo A2_SECRETS=<folder>`
for another place). Delete it once the server is set up: everything in it
is then in place on the server, and the password manager has the copy.
Everything is the same as on home unless marked.

| File | What |
|---|---|
| `server.conf` | **this server's own** settings: start from `secrets.example/server.conf` (`DNS_NAME` = its host name with A + AAAA, for IPv6) |
| `a2contracts.env` | A2 Contracts' `backend/.env` from home, with **`SERVER_ROLE=standby`** |
| `a2contracts-secrets/` | the files in home's `/usr/data/a2contracts/.secrets/` (APNs `.p8`, Firebase `.json`, VAPID `private_key.pem`) |
| `bi-inventory.env` | BI Inventory's `backend/.env` from home, unchanged |
| `bi-inventory-secrets/` | leave it out: BI's `.p8` comes from `a2contracts-secrets/`; only for a key file BI alone would have |
| `a2contracts-worker.env` | `A2_WORKER_TOKEN=<token>` and `A2_WORKER_PROCESSES=4` (jobs at a time; 4 fits a 32 GB server): this server's own heavy-job worker. Change the number later in `~ssh-deploy/.config/a2contracts-worker.env` and restart `a2contracts-worker`. Make the token on the primary (home), as the app user: `cd /usr/data/a2contracts/backend && .venv/bin/python manage.py create_worker_token <SERVER_NAME>` |
| `pgbackrest.conf` | home's `/etc/pgbackrest/pgbackrest.conf`, byte for byte |
| `cloudflare-a2cons.ini` | home's `/etc/letsencrypt/cloudflare-a2cons.ini` |
| `cloudflare-busterinn.ini` | home's `/etc/letsencrypt/cloudflare-busterinn.ini` |
| `deploy_authorized_keys` | the deploy user's `~/.ssh/authorized_keys` from home (GitHub's deploy key) |

## 2. Run it

In tmux (`tmux new -s setup`): the database copy takes about 10 minutes.

```sh
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/a2cons-com/a2-server-setup/main/install.sh)"
```

It installs the packages (Postgres 18, pgBackRest, Redis, Apache, certbot,
Python, Node, libvips, ffmpeg), makes the deploy user and folders, puts
the `.env` and key files in place, makes Postgres the standby of home,
starts its own heavy-job worker (it takes jobs from whichever server is
primary, so home's today), gets the certificates (Cloudflare DNS, so it works while DNS points at
home), sets up both Apache sites, `a2-switch` and the apps' services, and
builds the HDR photo tool. It stops with a clear message if something is
missing; fix it and run the same command again: done steps are skipped.

## 3. The deploys

In **both** repos (a2cons-contracts and bi-inventory): Settings > Secrets
and variables > Actions > Variables > `DEPLOYMENT_HOST`, add `,<IP>` (with
`:<port>` if this server's SSH port isn't the `DEPLOYMENT_PORT` secret),
then re-run the latest deploy. Nothing else to run here.

## 4. Done

The deploys start the services (the timers are already on). Running the
same command again any time only checks: services, the standby's lag, the
site answering locally, `check_required_settings`, `transition_check` and
`a2-switch status`.

Switching the primary later: `a2-switch` (a2cons-contracts
`deploy/README.md` 7h).

## Keeping `files/` current

On the Mac, with a2cons-contracts and bi-inventory checked out next to
this repo: `./sync-files.sh`, then commit and push.
