# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

Production / manual-QA **deployment stack** for the SIEM Source Onboarding Tracker, organized as several independent **labs** — mirroring the app repo's `containers/` directory (`containers/default`, `containers/mariadb-multimaster`, `containers/mariadb-galera`) — but with every service in every lab a **pulled registry image**, never built from source: the app always runs the published public image `ngmaibulat/usiem-tracker:latest` (versioned `vX.Y.Z` / timestamp tags exist for rollback), and every dependency (MariaDB, Postgres, Redis, Squid, Meilisearch, MinIO) is a stock upstream image (MariaDB currently pre-GA: `quay.io/mariadb-foundation/mariadb-devel:13.1-preview` in `default`/`mariadb-multimaster` — 13.1 has no official Docker Hub tag yet — and `mariadb:13.0.1-rc` in `mariadb-galera`, the closest 13.x whose image ships a working Galera provider; re-pin everything to `mariadb:13.1.x` on GA). No lab runs a mail catcher — every lab requires a real mail server, configured by the wizard (HTTP API) or at `/admin/smtp` (either transport). There is no application code, no package manager, no test suite.

Each lab is a **fully self-contained Compose project** in its own subdirectory under `labs/` — own `docker-compose.yml`, own `example.env`, own README, own DB config/init files, own compose project name and host ports — but every lab's nginx binds host 80/443 (the only web entry point in every lab; the app publishes no ports), so only one lab can be up at a time. All other published ports stay distinct per lab. `cd` into a lab before running any `docker compose` command; there is no root-level compose file. Every bind mount inside a lab is `./`-relative to that lab's own compose file, so a lab directory is movable as a unit — which is how `playbooks/` deploys one to a remote host.

| Lab | Mirrors | Topology | Ports |
|---|---|---|---|
| [`labs/default/`](labs/default/README.md) | `containers/default` | nginx (TLS) → app → MariaDB master+2 slaves (domain) + Postgres (control) + Redis + Squid + MinIO + Scheduler | 80, 443 |
| [`labs/mariadb-multimaster/`](labs/mariadb-multimaster/README.md) | `containers/mariadb-multimaster` | nginx (TLS) → app → 2-node circular MariaDB replication (binlog/GTID) + Postgres (restore-helper only) + MinIO + Scheduler | 80, 443, 3336-3337, 5443 |
| [`labs/mariadb-galera/`](labs/mariadb-galera/README.md) | `containers/mariadb-galera` | nginx (TLS) → app → 3-node Galera cluster + Postgres (restore-helper only) + MinIO + Scheduler | 80, 443, 3346-3348, 5445 |

`labs/default/` is the only fully prod-shaped lab (squid egress proxy, Meilisearch, control plane pinned to a separate Postgres). All three labs now run MinIO-backed S3 uploads, for both the rich-text editor's pasted images and the GeoIP `.mmdb` behind enrichment (FR-59), and all three raise `BODY_SIZE_LIMIT` to 200 MB — adapter-node's own 512 KB default would reject an `.mmdb` upload as a malformed body. The other two are DB-topology-focused QA/exploration labs (control plane derives from the same MariaDB backend); like every lab they front the app with their own nginx on 80/443 (wizard-generated config/TLS, app unpublished) — see each lab's own README for full detail, architecture notes, and gotchas specific to it.

**This repo is public.** Each lab's `.env` (and `labs/default/nginx/certs/*.pem`, `playbooks/inventory.txt`, `playbooks/secrets.yml`) are gitignored secrets; docs use placeholders (`<prod-host>`, `<prod-user>`). Never commit real hostnames, credentials, or certs.

## Commands

Every lab follows the same three-command pattern, run from inside the lab's own directory:

```bash
cd labs/<lab>                      # default | mariadb-multimaster | mariadb-galera
cp example.env .env
docker compose pull                # fetch the published image
docker compose up -d               # bring the stack up — the app applies its own pending migrations at startup (FR-47) before serving traffic
```

The same two commands are both first deploy and update procedure — pending migrations always apply automatically before the app starts serving traffic, because the app itself migrates its registry-resolved connections (both planes) at every boot (FR-47: advisory-lock protected against concurrent starts, opt out with `AUTO_MIGRATE=off`), so new code can never boot on a stale schema. There is no separate migrate service/container in any lab. See each lab's README for lab-specific verify/bring-up notes (e.g. `labs/mariadb-galera` needs `mkdir -p data/mariadb-logs` first).

To run the same thing on a remote host instead, use `playbooks/` (below) — it is the same compose workflow, executed over SSH.

Never run on a lab you care about: `docker compose down -v`, `docker volume rm <project>_*_data`, `docker system prune --volumes` — these destroy the database.

## Shared gotchas (apply to every lab)

- **Rollback** = re-point `latest` at a previous tag in the registry (`docker buildx imagetools create -t ...:latest ...:<tag>`), then pull + up in the affected lab. Rolling back the image does not roll back migrations.
- **MariaDB passwords are set-once.** Every lab parameterizes MariaDB/Postgres passwords via `.env`, but the official images only honor them on a *fresh* data volume — changing a password in `.env` later has no effect on an already-initialized volume.
- **nginx waits for `app`; it does not retry it.** nginx resolves the names in its `upstream` block once, while parsing the config, and treats a failure as fatal — so if `app` is not resolvable at the moment nginx starts, nginx exits. `restart: unless-stopped` then backs off exponentially to ~65s, which means the proxy stays down for up to another minute after the dependency finally arrives. Once, on a real deploy, it did not come back on its own at all: nginx was still logging `host not found in upstream "app:3000"` six minutes and six attempts after the app was healthy and resolvable from every other container, and only `docker compose up -d --force-recreate nginx` cleared it (that has not reproduced in a clean local repro — the cause is not established, so treat it as a known hazard rather than a mechanism). Every lab's nginx therefore gates on `depends_on: app: condition: service_healthy` *and* blocks on `until getent hosts app` inside its `command` before exec'ing nginx, so the loop is never entered. The practical consequence: `docker compose up` now sits at nginx until the app is healthy, and on a fresh install that wait is dominated by MariaDB initializing an empty volume, not by the app. If the stack does not answer on 80, `docker compose ps` is the first place to look — nginx carries a healthcheck, so "started" and "serving" are distinguishable without reading logs.
- **Provider is a wizard choice, not an env mode.** Every lab sets `DB_MARIADB_URL` (and `default` also sets `DB_POSTGRES_URL`) — the only two DB-connection env vars the app reads (see the app repo's CLAUDE.md, Environment section). Neither decides which plane uses which provider at runtime; that's a one-time choice made in the Initial Configuration Wizard and stored in the connection registry, which the app's own FR-47 auto-migrate then targets directly at every start — there is no CLI pre-migration step or `DB_PROVIDER`/`CONTROL_DB_PROVIDER` env var left in any lab's compose file.

## Ansible deploy (`playbooks/`)

Deploys **`labs/default` only** — the sole prod-shaped lab — to the hosts in `playbooks/inventory.txt` (gitignored; `inventory.example.txt` is the tracked template). Flat, no roles, modeled on the sibling `mailer-api` repo's playbooks: `ansible.cfg` lives *inside* `playbooks/` and names the inventory, so `-i` is never typed and every command runs from that directory. `./deploy.sh` is the single entry point (`all` | `baseline` | `deploy` | `update` | `check`); everything after the stage passes straight through to `ansible-playbook`.

`deploy.yml` installs Docker itself (so it does not depend on `baseline.yml` having run), copies `labs/default/`'s contents to `/opt/siem-source-tracker/` on the target with `ansible.builtin.copy`, templates `.env` there from `templates/env.j2` at mode 0600, and brings the stack up with `community.docker.docker_compose_v2` + `pull: always` — the only collection used, and the whole update mechanism, since the compose file hardcodes `:latest` and the app migrates itself at startup (FR-47). The remote directory basename is the Compose project name (`siem-source-tracker`, matching the legacy `deploy_app.sh` layout so an existing prod host keeps its volumes); override with `siem_compose_project` if a host's volumes were created under a different name. The copy is recursive and would otherwise leave `labs/default/nginx/certs/*.pem` — reference certs for manual setups, which nothing mounts — on the target, so a follow-up task deletes them there; that also cleans hosts deployed before the task existed, since `copy` copies rather than mirrors. Readiness is then two waits, not one: the app container reporting healthy (120 × 10s, sized for a fresh MariaDB volume plus FR-47's first migration), then `http://127.0.0.1/` answering (120 × 5s). Split so a timeout names which half is stuck.

Every `.env` key is optional, exactly as in `labs/default/example.env`, so each is `is defined`-guarded in the template and an unset var falls through to the compose file's own `${VAR:-default}`. `vars.yml` is tracked and deliberately holds **no** secrets — pass passwords with `-e` or from a vaulted `playbooks/secrets.yml` (gitignored). The playbooks deliberately do not back the databases up, pin an image version, run the configuration wizard, issue certificates, or manage a firewall — see `playbooks/README.md`, "What this does not do, on purpose".

## Legacy scripted deploy (`scripts/`)

Repo-root `scripts/` — kept but superseded by the plain compose workflow above (and, for a remote host, by `playbooks/`), and specific to the `default` lab (the only prod-shaped one) even though the scripts live at the repo root rather than under `labs/default/`. `scripts/DEPLOY.md` (in Russian) documents it fully: `deploy-prod.ps1` builds/pushes from a Windows dev machine (app repo checkout expected next to this **deploy** repo, override with `-AppRepo`; the script derives that sibling path from its own location, so it must stay at `scripts/` off the repo root) and SSHes to run `deploy_app.sh` on prod at `/opt/siem-source-tracker/` (backup → pull → up — the app migrates itself on start, no separate migrate step). The `[image_tag]` argument to `deploy_app.sh` is a label for the backup filename only — the stack always runs `latest`. `generate-self-signed.sh` writes `privkey.pem`/`fullchain.pem` into `labs/default/nginx/certs/` for manual (non-wizard) setups.

Note: `DEPLOY.md` predates the multi-lab split and in places still describes `docker-compose.yml`/`nginx/` as sitting at the repo root — they're under `labs/default/` now. The `scripts/` location and invocation examples in it are correct as-is; the prose describing what gets copied to prod is the stale part.
