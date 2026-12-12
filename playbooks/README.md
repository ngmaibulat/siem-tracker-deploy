# Ansible deployment

Deploys and updates the **`default` lab** — the prod-shaped one — on **Ubuntu Server 24.04 or 26.04**. One Compose stack, one directory on the target, no sibling services to orchestrate, so this is two flat playbooks, no roles.

It is the `docker compose pull && up -d` workflow from [the repo-root README](../README.md), executed over SSH, with Docker installed for you and the `.env` written from one source.

```bash
cd playbooks
cp inventory.example.txt inventory.txt
vim inventory.txt          # name your host
./deploy.sh
```

That is the whole first deploy. Then open the host in a browser and run the Initial Configuration Wizard — the playbook prints the URL and says so.

## Files

| File | What it is |
|---|---|
| `deploy.sh` | The entry point. Every ansible call for this stack lives here. |
| `baseline.yml` | Host hygiene: packages, unattended upgrades, time, locale, prompt. Knows nothing about the tracker. |
| `deploy.yml` | The stack: Docker, the lab tree, `.env`, `docker compose up`, and a readiness check. |
| `rproxy.yml` | `ngm-rproxy` on the host, only where `siem_rproxy_port` is set. `deploy.yml` imports it at its end. |
| `vars.yml` | Every variable the playbooks read. Tracked, and deliberately holds no secrets. |
| `templates/env.j2` | The stack's `.env`, written at mode 0600 on the target. |
| `inventory.example.txt` | Tracked template. Copy to `inventory.txt`. |
| `inventory.txt` | Your real inventory. **Gitignored** — this repo is public. |
| `ansible.cfg` | Names the inventory, so `-i` is never typed. Lives here, not at the repo root, which is why every command runs from this directory. |
| `requirements.yml` | One collection: `community.docker`, for `docker_compose_v2`. |

## deploy.sh

```
./deploy.sh                 # baseline, then deploy
./deploy.sh baseline        # host hygiene only
./deploy.sh deploy          # the stack only, including the Docker install
./deploy.sh update          # the fast path: pull and restart  (= --tags deploy,verify)
./deploy.sh rproxy          # only ngm-rproxy on the host: install or upgrade
./deploy.sh check           # dry run of both (--check --diff)
```

Anything after the stage passes straight through to `ansible-playbook`:

```bash
./deploy.sh deploy --limit siem.example.com
./deploy.sh deploy -e siem_app_url=https://siem.example.com
./deploy.sh deploy -e @secrets.yml --ask-vault-pass
./deploy.sh baseline -e baseline_reboot_if_required=true
SKIP_GALAXY=1 ./deploy.sh   # offline: skip the collection install
```

The bare-ansible equivalents, if you would rather not use the wrapper:

```bash
ansible-playbook deploy.yml
ansible-playbook deploy.yml --tags deploy,verify
ansible-playbook baseline.yml
```

## What a deploy actually does

1. Installs Docker Engine, the CLI and the **compose plugin** from Docker's own apt repository. Not `python3-docker`: `docker_compose_v2` drives the `docker compose` CLI on the target rather than the API through the Python SDK.
2. Copies the *contents* of `../labs/default/` to `/opt/siem-source-tracker/` on the target, preserving modes — `mariadb/init/01-init.sh` has to stay executable or a fresh volume comes up with no control-plane database.
3. Templates `.env` there at mode 0600 from `templates/env.j2`.
4. Brings the stack up with `community.docker.docker_compose_v2`, `pull: always`.
5. Waits for `http://127.0.0.1/` **on the target** to answer, then prints the URL to open.

## Updating

```bash
./deploy.sh update
```

Deploy and update are the same run; `update` only skips the Docker install. There is no migrate step to sequence: the compose file hardcodes `ngmaibulat/usiem-tracker:latest`, and the app applies its own pending schema migrations at every start (FR-47, advisory-lock protected) *before* it serves traffic. `pull: always` on the one compose task is the entire update mechanism.

Once the checks pass, the run ends with `docker image prune --force`: each release leaves the previous `latest` on the host as an untagged image, and without this they fill the disk. Only untagged images that no container uses are removed; tagged images and volumes are kept. A failed cleanup is reported but does not fail the deploy.

Rolling the image back is a registry operation, not a playbook one — re-point `latest` at a previous tag (`docker buildx imagetools create -t ...:latest ...:<tag>`), then `./deploy.sh update`. **Rolling the image back does not roll migrations back.**

## Secrets

`vars.yml` is tracked in a public repository and holds none. Every `.env` key is optional and undefined by default, so an unset variable emits no line and the compose file's own `${VAR:-default}` applies.

To set the database passwords, pass them at run time:

```bash
./deploy.sh deploy -e siem_mariadb_password=...
./deploy.sh deploy -e @secrets.yml --ask-vault-pass   # ansible-vault create secrets.yml
```

`playbooks/secrets.yml` is already gitignored for the second form.

**Set them before the first deploy, or not at all.** The official MariaDB image honours a password only while initialising a *fresh* data volume. Setting one later rewrites `.env` on the host and changes nothing in the database — the old password still works, the new one does not, and the app stops being able to connect the moment something re-reads the URL. Fixing that means `ALTER`ing the accounts by hand as well.

## The baseline playbook

`./deploy.sh baseline` — packages up to date, `unattended-upgrades` on with automatic reboots **off**, `systemd-timesyncd` running, timezone UTC, `LANG`/`EDITOR` in `/etc/environment`, and a prompt with a red hostname so a terminal on this host does not look like a terminal on any other.

It is the slow half, and it never reports zero changes — an `apt dist-upgrade` reports `changed` whenever it upgrades anything, which is correct. When a kernel update leaves a reboot pending, the run says so and does not take it; the stack's `unless-stopped` policy would bring the containers back, but "comes back" is not "came back correctly" and nothing here watches. Take it when the window suits you:

```bash
./deploy.sh baseline -e baseline_reboot_if_required=true
```

## Backups

The application makes them; this playbook only fetches them.

Every night at 03:00 (the app's timezone, editable at `/admin/scheduler`) the app writes one archive to `/opt/siem-source-tracker/backups/`:

```
siem-backup-20260822T030014Z.tar.gz
siem-backup-20260822T030014Z.tar.gz.sha256
```

Inside it: a dump of **both** database planes — each read from the connection registry rather than assumed — the registry itself, and every uploaded object from S3/MinIO. An admin can also start one from `/admin/backups`, and every run mails a report to every admin. Archives older than 14 days are removed by the app after a run that succeeded.

Pull them onto this machine:

```bash
./deploy.sh backups                                    # → ../backups/<host>/
./deploy.sh backups -e siem_backup_dest=/mnt/vault/siem
```

It fetches archives and sidecars, then verifies each one locally with `sha256sum -c`. Re-running is cheap: a file that already matches is skipped. **It never deletes anything on the host** — retention is the app's job, so a failed fetch cannot destroy the only copy.

> ⚠ **An archive is a credential, not a data export.** It contains the control-plane dump (password hashes, TOTP secrets, SMTP passwords) *and* `registry.sqlite`, which holds the key those are encrypted with. Whoever has the file has the installation. The host directory is `0700` owned by uid 1000, the fetch destination is `0700` and gitignored, and neither belongs on a share or in a mail attachment. This is a different artifact from the "DB backup" download higher up the same admin page, which is deliberately safe to hand around.

Restoring is a manual procedure today — see the app repo's `docs/fr/FR-95.md`. Having backups is not the same as having tested restores; rehearse one somewhere that is not production.

## ngm-db on the host

A host can run its database as **ngm-db** (our MariaDB distribution, app FR-117)
installed from the `.deb` as the `ngm-db` systemd unit, instead of the `mariadb`
container. Set it per host in `inventory.txt`:

```
<prod-host> ansible_user=root siem_db_backend=ngm-db-host
```

The deploy then layers `labs/default/docker-compose.ngm-db.yml` over the base
file (and writes `COMPOSE_FILE=` into `.env`, so a hand-run `docker compose`
in the stack directory sees the same stack), reads the host's `ngmdb` gid for
the app's read access to `/var/log/ngm-db`, and links `mariadb.err → error.log`
there for `/admin/logs`. It **refuses** to run with the default `container` on a
host where `/etc/ngm-db/my.cnf` exists, because that would restart the old
container and strip the app's ngm-db wiring while its registry still names
`ngm-db` — an outage, not a rollback.

What the playbook does **not** do: install the package, issue the certificate,
create the `siem` account, or move data. The host contract is in the override's
header comment: ngm-db listening on `127.0.0.1` and the network gateway
`172.18.0.1` only (never `0.0.0.0`), its CA at `/etc/ngm-db/tls/ca.pem` with
`DNS:ngm-db` on the server certificate, `siem@'172.18.%'` with `REQUIRE SSL`,
and a systemd drop-in ordering it after `docker.service` with
`Restart=on-failure` (the gateway address exists only once Docker is up).

Moving an existing install, with the app and scheduler stopped: dump both
databases from the container, load them into ngm-db, compare row counts table
by table, then re-point both registry rows on a copy of
`/app/data/registry.sqlite` with the app repo's `scripts/registry-repoint-db.ts`
(`DB_HOST=ngm-db`, `DB_SSL_MODE=verify-ca`) and copy it back. Then
`docker compose --profile container-db down` (no `-v`: the old volume is the
rollback copy) and `up -d` with the override — the network is recreated on the
pinned subnet, so restart `ngm-db` once it exists. Rollback: put the saved
registry back, drop the override (`siem_db_backend` and the `.env` lines), `up -d`.

### The cache and the sessions in ngm-db (app FR-184)

The app keeps its cache, burst rate limits and sign-in sessions in the `redis`
container unless told otherwise. ngm-db's in-memory engine MEMSTORE can hold
them instead (ngm-db 13.1.2-12 or newer, app 0.4.140 or newer). Two steps:

1. On the host, load the engine: create `/etc/ngm-db/conf.d/50-tracker-engines.cnf`
   and restart `ngm-db`.

   ```ini
   [mariadbd]
   plugin_maturity = experimental
   plugin_load_add = ha_memstore
   memstore_memory_limit = 256M
   ```

2. On the host's line in `inventory.txt`, `siem_cache_driver=memstore`, then
   `./deploy.sh update`. Like `siem_db_backend`, it has no default in `vars.yml`.

Everyone is signed out by the change, and again by **every later restart of
ngm-db**: MEMSTORE keeps nothing on disk. The engine is marked experimental; if
it crashes, the whole database restarts with it, not just the cache.

With `memstore` (or `none`) the deploy no longer starts the `redis` container
(`docker-compose.no-redis.yml`), but it does not stop a running one: once the
switch looks good, `docker stop siem-source-tracker-redis`.

Back to Redis: remove `siem_cache_driver`, `./deploy.sh update`, which starts
`redis` again on its old volume. Going back to an app image **older than
0.4.140** also needs `docker exec siem-source-tracker-redis redis-cli FLUSHDB`
first, or sessions revoked in the meantime come back to life.

### Search in ngm-db (app FR-185)

Full-text search runs in the `meilisearch` container unless told otherwise.
ngm-db's SEARCHSTORE engine can do it instead (ngm-db 13.1.2-12 or newer, app
0.4.142 or newer). Three steps:

1. On the host, load the engine into the running server. No restart is needed
   when `plugin_maturity = experimental` is already set (it is once MEMSTORE is
   configured as above), and `mysql.plugin` loads it again at every later start:

   ```sql
   INSTALL SONAME 'ha_searchstore';
   SET GLOBAL searchstore_flush_log = 2;
   ```

   To keep the second setting after a restart, add
   `loose_searchstore_flush_log = 2` to `/etc/ngm-db/conf.d/50-tracker-engines.cnf`.
   Do not also add `plugin_load_add`: one of the two ways is enough.

2. The app account needs rights on its index database. An account with
   `ALL PRIVILEGES ON *.*` already has them; otherwise (`_` is a wildcard, hence `\_`):

   ```sql
   GRANT ALL PRIVILEGES ON `siem\_source\_tracker\_search`.* TO 'siem'@'172.18.%';
   ```

3. On the host's line in `inventory.txt`, `siem_search_driver=searchstore`, then
   `./deploy.sh update`. Like `siem_db_backend`, it has no default in `vars.yml`.

The app builds the index itself; until it is ready, search is a substring match
in the database. `/admin/search` shows the driver, the state and any missing
grant. The engine is marked experimental; if it crashes, the whole database
restarts with it.

With `searchstore` (or `none`) the deploy no longer starts the `meilisearch`
container (`docker-compose.no-meilisearch.yml`), but it does not stop a running
one: once the switch looks good, `docker stop siem-source-tracker-meilisearch`.

Back to Meilisearch: remove `siem_search_driver`, `./deploy.sh update`, which
starts `meilisearch` again on its old volume; the app rebuilds the index there.
To unload the engine as well, only after that: drop the
`siem_source_tracker_search` database, then `UNINSTALL SONAME 'ha_searchstore'`.

### Upgrading the ngm-db package

By hand, like the install: copy the `.deb`s (from the ngm-db repo's `dist/`) to
the host and `dpkg -i ngm-db_<ver>_amd64.deb ngm-db-webui_<ver>_amd64.deb`.
The package's postinst restarts `ngm-db` and runs `mariadb-upgrade` itself
(about 20 s of database downtime); the app's pool reconnects with no action.
Before it: dump both databases with the *installed* client and tar
`/etc/ngm-db` plus `/etc/systemd/system/ngm-db.service.d`, and keep the
previous `.deb`s beside them, since a downgrade is the same `dpkg -i`. After it:
`/api/health`, the app log, and `ss -ltn | grep 3306` (both addresses). The
2026-12-11 upgrade 13.1.2-10 → -11 kept its kit in `/root/ngm-db-upgrade-11/`.
From -11 on, the host has no `mariadb-dump`/`mariadb-import`/`mariadb-binlog`
(`ngm-dbctl backup` replaced them); the app's nightly backup is unaffected,
because it dumps with its container's own client.

### ngm-db's own database backup (trial, since 2026-12-11)

Beside the app's nightly archive, ngm-db makes a logical backup of the two
tracker databases. It is a schedule of the ngm-db web UI, kept in
`/etc/ngm-db/backup.json` on the host, **not** in this repo and not applied by
the playbook. Recreate it on a rebuilt host through the web UI's Backups page
(or `PUT /api/backups/schedules`):

```json
{"schedules": [{"name": "tracker-logical", "enabled": true, "kind": "logical",
  "databases": ["siem_source_tracker", "siem_source_tracker_control"],
  "every": "daily", "at": "01:00", "keep": 14}]}
```

It runs at 01:00 host time (UTC), one hour after the app's 03:00 Moscow / 00:00
UTC archive, through the web UI's agent as root, which logs in over the local
socket, so it needs no `backup enable`, no binlog setting and no account of its
own. A failed run raises the web UI's `alert.backup`. The repository is
`/var/lib/ngm-db-backup/logical` (deduplicated: about 2.6 MB per run today).
Check and restore it on the host:

```bash
/opt/ngm-db/bin/ngm-dbctl backup list   -kind logical
/opt/ngm-db/bin/ngm-dbctl backup verify -kind logical
```

`ngm-dbctl backup load -repo <dir> -backup <id>` recreates **both databases
under their own names**: never run it against the production server. Rehearse
it on a copy of the repository in a throwaway ngm-db (the first run was
restored that way: 145 tables, row counts identical to production).

It is **database-only**. It holds neither the connection registry (and its
`app.secret`) nor the uploaded objects, so it can at most replace the database
part of the app's archive, never the archive. `./deploy.sh backups` does not
fetch it. Once it has proven itself, the plan is to retire only that database
part (an app-side change, FR-95).

## ngm-webgateway instead of squid

By default the app's outbound HTTP/HTTPS goes through the stack's `squid`
service. To send it through `ngm-webgateway` installed on the host (its .deb),
set this on the host's line in `inventory.txt`:

```
siem_egress_proxy=http://172.18.0.1:3128
```

It becomes `EGRESS_PROXY` in the stack's `.env`, and the app's
`HTTP_PROXY`/`HTTPS_PROXY`. Like `siem_db_backend`, it describes a machine, so
it belongs in the inventory and not in `vars.yml`.

- With ufw on, the containers need a rule to reach the host:
  `ufw allow from 172.18.0.0/16 to 172.18.0.1 port 3128 proto tcp`.
- The deploy then no longer starts `squid` (`docker-compose.no-squid.yml`), but
  does not stop a running one: `docker stop siem-source-tracker-squid`. To go
  back, remove the variable and run `./deploy.sh update`.
- `/admin/logs` still tails squid's log, which stops growing; the gateway's
  access log is in its own management UI (127.0.0.1:9090 on the host).

## ngm-rproxy beside nginx

`rproxy.yml` runs `ngm-rproxy` as a service of the host and serves the same app
on a port of its own, while the stack's nginx keeps 80 and 443. It needs ngm-db
on the host (above, 13.1.2-11 or newer) with `plugin_maturity = experimental`.
Build the package first, in the ngm-reverse-proxy checkout on this machine:
`make packages`. Then add to the host's line in `inventory.txt`:

```
siem_app_loopback_port=3000 siem_rproxy_port=444 siem_rproxy_src=~/projects/ngm-reverse-proxy
```

| Variable | |
|---|---|
| `siem_app_loopback_port` | Publishes the app on `127.0.0.1` of the host (`docker-compose.rproxy.yml`), where the proxy reaches it. Docker would otherwise keep it inside its network. |
| `siem_rproxy_port` | HTTPS port of the proxy, and the switch: a host without it has no proxy. |
| `siem_rproxy_src` | The checkout. The newest `out/pkg/ngm-rproxy_*_amd64.deb` is deployed; nothing is built. |
| `siem_rproxy_allow_from` | Optional: addresses that ufw lets in, with commas (`192.0.2.0/24,198.51.100.7`), or `any`. Unset: the firewall is left alone. Removing one here does not remove its rule. |
| `siem_rproxy_admin_port` | Optional, default 9091 (ngm-webgateway has 9090). Only on `127.0.0.1`. |
| `siem_rproxy_allow_untrusted` | Optional: accept a certificate that is self-signed or from a private CA. |

The first time, the app has to get its loopback port before the proxy:

```bash
./deploy.sh update      # the stack, then the proxy
```

After that, `deploy` and `update` bring the proxy to the latest build too, after
the stack. `./deploy.sh rproxy` does only the proxy and leaves the app alone.

**Once**, on an empty proxy: two ngm-db plugins, the database `ngm_rproxy` with
two accounts (random passwords, kept only in `/etc/ngm-rproxy/ngm-rproxy.json` on
the host), and the configuration translated from nginx's own file. It is never
written again: from then on it belongs to the proxy's admin UI. Changing
`siem_rproxy_port` or `siem_app_loopback_port` later has to be done there as well.

**Every run**: the package if the build is newer, the schema, and the app's
certificate if it changed. **The app renews the certificate for nginx only**, so
run `./deploy.sh rproxy` after a renewal, or 444 will serve the old one until it
expires.

- An upgrade restarts the proxy: requests in flight get 30 seconds, new ones are
  refused until it is back. nginx is not affected.
- Versions count commits (`0.0.27`). A package built again from the same commit
  has the same version and is not installed; the run says so. An older build is
  refused, because the database schema does not go back.
- Every run ends with checks from the host: 200 through the proxy, 403 for
  `/api/scheduler/`, and 200 through nginx. If one fails, so does the run.
- The proxy accepts connections as soon as it starts. If ufw already allows the
  port, it is reachable before these checks are done.
- By hand, once: create the administrator (the run prints how) and back up
  `/etc/ngm-rproxy/kek`.
- `./deploy.sh check` shows the installed version and the build that would be
  deployed, and no more.
- To go back: `systemctl disable --now ngm-rproxy` on the host, and take the
  variables out of the inventory.

## ngm-rproxy instead of nginx

`siem_rproxy_port=443` on the host's line means the proxy has 80 **and** 443. The
deploy then no longer starts `nginx` (`docker-compose.no-nginx.yml`), but does
not stop a running one, and it does not change the proxy's listeners. The switch
itself is by hand, once, on a host that already ran with port 444:

1. Add to the proxy's configuration: listeners `http` 80 and `https` 443, the
   redirect from HTTP, and a route without redirect for
   `/.well-known/acme-challenge/` (the app renews its certificate through it).
   `ngm-rproxy import-nginx app.conf` writes all of these. Check that **no other
   route for the same host** comes first: one made in the admin UI has order 0,
   no original `Host` header (every upload then gets 403) and a 30 MB limit.
2. `docker stop siem-source-tracker-nginx`, then at once
   `ngm-rproxy ctl --direct apply FILE`. The proxy refuses ports that are taken.
3. Set `siem_rproxy_port=443` in `inventory.txt` and run `./deploy.sh update`.

- **The certificate**: let the proxy get its own. In its configuration set
  `acme_directory` (`https://acme-v02.api.letsencrypt.org/directory`) and
  `acme_email`, and `acme: true` on the route; then
  `ngm-rproxy cert default acme-ROUTE`. It renews that one itself
  (`ngm-rproxy ctl --direct acme`), and the deploy stops importing the app's.
  Without this, the proxy gets the app's renewed certificate only from
  `./deploy.sh rproxy` (or any deploy).
- The app goes on renewing its own copy, which is what nginx would need again.
- The proxy needs no restart when the app container is replaced: it connects to
  `127.0.0.1`, not to a container address.
- `/admin/logs` still tails nginx's log, which stops growing; the proxy's access
  log is in its own admin UI.
- An upgrade of the proxy now interrupts Tracker for some seconds.
- To go back: `ngm-rproxy ctl --direct rollback VERSION` to a revision without 80
  and 443 (`ctl --direct revisions`), `docker start siem-source-tracker-nginx`,
  and `siem_rproxy_port=444` in the inventory.

## What this does not do, on purpose

**It does not take a backup before deploying.** The legacy `../scripts/deploy_app.sh` takes a `mariadb-dump` of both planes before pulling, which reads as a safety net and is not one: a dump left on the same host, without the connection registry (which holds the key the control plane's secrets are encrypted with) or any uploaded object, is not a backup of the install. What replaced it is the app's own nightly full backup (FR-95) plus `./deploy.sh backups` — see Backups below. A deploy does not trigger one, deliberately: the useful backup is last night's, taken from a quiet system, not one raced against the pull.

**It does not pin an image version.** The compose file hardcodes `:latest` — see Updating above for what rollback actually means.

**It does not configure the application.** No admin account, no app URL, no SMTP server, no TLS certificate, no forecast target date. All of those live in the database and the connection registry, written by the Initial Configuration Wizard on first boot and edited under `/admin` afterwards. A second place to set them would be a second source of truth.

**It does not manage a firewall, harden SSH, or cap journald.** One exception: `siem_rproxy_allow_from`, above. And it does not deploy the other labs — those are workstation QA environments for poking at MariaDB replication topologies, and a host can run exactly one stack anyway.

## Things worth knowing before you debug it

**The Compose project name comes from the directory basename.** `labs/default/docker-compose.yml` has no `name:` key, so `/opt/siem-source-tracker` gives the project name `siem-source-tracker` and volumes named `siem-source-tracker_app_data`, … — the same names the legacy scripted deploy produced, which is why `siem_app_dir` defaults to that path. Change the path and an existing install's volumes orphan: the stack comes up healthy, empty, and offering you the wizard. `siem_compose_project` exists to say otherwise. Check before the first run:

```bash
docker volume ls | grep _app_data
```

**An empty `.env` is a valid deploy.** `labs/default/example.env` opens with "`--- Required ---` Nothing", and that is literal: the app generates its own `APP_SECRET` on first boot and persists it in the connection registry on the `app_data` volume.

**The port-80 readiness check is deliberately loose, and by itself it proves less than it looks.** It accepts 200 and any redirect, from `127.0.0.1` on the target. On a fresh host nginx is serving the bootstrap HTTP-only config the app's entrypoint seeds before the wizard has ever run; on a configured one you get a redirect to HTTPS. The catch: on a TLS-configured install that redirect is served by **nginx itself**, without the request ever reaching the app — so this check passes on a stack whose proxy is 502ing on every real request. That happened. It is why there is now a third wait.

**Readiness is three waits, not one.** First the `app` container reporting `healthy` (120 × 10s), then HTTP on port 80 answering (120 × 5s), then `https://127.0.0.1/` returning anything below 500 (24 × 5s, `validate_certs: false`). The first two are split because only the first is slow — on a fresh host it covers MariaDB initializing an empty volume and then FR-47 applying the schema on both planes, which has been observed at ten minutes — and because a timeout should say which half is stuck rather than only that port 80 never answered. The third is the one that actually goes through the proxy to the app. A refused connection on 443 passes it immediately and on purpose: that just means the wizard has not issued a certificate yet, which is the normal state of a fresh host. A 5xx is what it fails on, with a message naming the likely cause. Note that `The stack is up` is itself no longer instant: `labs/default`'s nginx gates on `app: condition: service_healthy`, so compose blocks there before starting the proxy. That buys a loud `dependency failed to start` when the app cannot come up at all.

**The deploy restarts nginx, and that is not cargo cult.** nginx resolves the name in its `upstream` block once, at config-parse time, and never re-queries Docker's DNS. An update replaces the `app` container, the replacement comes back on a new IP, and compose does not cascade recreation to dependents — so the proxy is left pointing at a container that no longer exists and returns 502 on everything, indefinitely. `nginx re-resolves the app upstream` restarts it after any changed run, which re-parses the config and re-resolves the name. The lab's nginx service also watches the resolved address itself and self-heals within 15s; this task just means the deploy does not hand back a host that is still 502ing. It is skipped when the compose run reported no change, and on a `--tags verify` run.

**Files are copied, not mirrored.** `ansible.builtin.copy`, not `synchronize` — stock `ansible-core`, no second collection. A file *deleted* from `labs/default/` is not deleted on the target. The first thing that left behind was `nginx/` — a reference proxy config and a self-signed pair for manual TLS setups, both since dropped from the lab — which the stack never mounted anyway (nginx reads the `proxy_conf` / `proxy_certs` volumes, filled by the wizard). On a host deployed before that, `rm -rf /opt/siem-source-tracker/nginx` clears it; nothing reads it either way. The same goes for `mariadb/init-master/` and `mariadb/replication.cnf` on a host deployed before the single-node layout: the `mariadb` service mounts `mariadb/init/` and `mariadb/server.cnf` instead, so the old files are inert and `rm -rf /opt/siem-source-tracker/mariadb/init-master /opt/siem-source-tracker/mariadb/replication.cnf` clears them. The orphaned Postgres and replica *volumes* are a separate, irreversible decision — see `labs/default/README.md`, "Upgrading an install from the master+replicas layout".

**`host_key_checking` is left on.** The sibling `mailgw-deploy` playbooks disable it, correctly, for throwaway lab VMs. This host terminates TLS and holds both planes' database passwords. Run `ssh-keyscan` once.
