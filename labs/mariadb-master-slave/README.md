# mariadb-master-slave

Manual-QA lab for **SIEM Source Onboarding Tracker** on a replicated MariaDB: 1 master + 2 async binlog/GTID replicas holding both planes (app source lives in the separate `siem-tracker` repo; see the [repo-root README](../../README.md) for the full list of labs). This was `labs/default` — the production stack — until production went to a single MariaDB node; it is kept for QA of replication behaviour. **Production deploys [`../default`](../default), not this lab.** The app runs from the published Docker image `ngmaibulat/usiem-tracker:latest` — nothing is built on the host. Topology mirrors the app repo's `containers/mariadb-master-slave` dev lab (plus MinIO for uploaded binaries — rich-text images and the GeoIP `.mmdb`), but every service here is a pulled registry image rather than built from source. Otherwise it is the same stack as `../default` (nginx/TLS, squid, Meilisearch, scheduler), so its container names are prefixed `siem-tracker-master-slave-*` rather than `siem-source-tracker-*`. Every lab's nginx binds 80/443, so only one lab can be up at a time. There's **no mail catcher here** — and none in the app repo's dev labs either, since one cannot answer the HTTP API the wizard configures. Outbound mail must be a real server, set up by the wizard (endpoint + token) or at `/admin/smtp` (either transport).

## Deploy

From this directory:

```bash
cd labs/mariadb-master-slave
cp example.env .env           # nothing is strictly required to fill in — see example.env's
                              # "--- Required ---"/"--- Optional ---" split (APP_URL/TARGET_DATE
                              # are set via the wizard below; pin them here only if you want a
                              # stable value across restarts)
chmod 600 .env               # it holds secrets — keep it owner-readable only

docker compose pull                # fetch the published image
docker compose up -d               # bring the stack up (runs pending DB migrations first, automatically)
```

Then, on the first deploy:

1. Wait until the app is online — `docker compose ps` shows the `app` service as `healthy` (the image ships a HEALTHCHECK). `up -d` will sit here on a first deploy: `nginx` gates on the app being healthy, and the app in turn waits out MariaDB initializing an empty volume. Ten minutes is normal; watch it with `docker compose logs -f mariadb-master app`. `nginx` reports `healthy` once it is actually serving on 80.
2. Open the host in a browser (the address behind nginx — same as `APP_URL` if you pinned it in `.env`) and follow the initial configuration wizard, which is where the app URL actually gets saved.
3. The app restarts when the wizard completes ("use containerized DB" for both planes points them at the master); once it is back online, consider restoring a DB backup from the UI (backups are managed in the app) to get realistic data replicating.

The same two compose commands are also the update procedure — re-run them to roll out a new image; the app applies its own pending migrations at startup (FR-47), so no separate migrate step is needed. `docker compose down -v` wipes all three node volumes together and re-bootstraps the replication from scratch.

## Manual QA

- **Email**: no lab runs a mail catcher — outbound mail (invites, password resets, notifications) needs a real server, configured by the wizard (HTTP API) or at `/admin/smtp` (either transport).
- **MariaDB replication**: both planes live on the master and replicate to the two async binlog/GTID replicas. Inspect it with `docker compose exec mariadb-master mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e '...'` (or `mariadb-slave1`/`mariadb-slave2`); no ports are published to the host, matching this repo's "only nginx is externally reachable" convention. A quick check that both replicas are attached and caught up:
  ```bash
  docker compose exec mariadb-slave1 mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e 'SHOW SLAVE STATUS\G' \
    | grep -E 'Slave_(IO|SQL)_Running|Seconds_Behind_Master|Gtid_IO_Pos'
  docker compose exec mariadb-master mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" -e 'SELECT @@gtid_binlog_pos'
  ```
  Both `Running` lines should say `Yes`, and the replica's `Gtid_IO_Pos` should match the master's `gtid_binlog_pos`. Same for `mariadb-slave2`.

## Architecture

- **Both planes on the replicated MariaDB** (FR-117 — MariaDB is the only database the app supports): `mariadb-master` + `mariadb-slave1`/`mariadb-slave2`, classic async binlog/GTID replication. The master holds the domain plane `siem_source_tracker` and the control plane `siem_source_tracker_control` (created by `mariadb/init-master/01-init.sh`, together with the `repl` account the replicas authenticate with). The app's `DB_MARIADB_URL` points only at the master — no read/write splitting; the replicas exist only to be inspected. `DB_MARIADB_URL` only seeds the wizard's "use containerized DB" shortcut — the choice is stored in the connection registry, never re-derived from env (see the app repo's CLAUDE.md, Environment section) — and the app migrates that registry-resolved target itself at every start (FR-47).
- **Volume contracts**: `app_data` (SQLite connection registry with encrypted creds, FR-31) must survive recreation, and `./backups` (a host bind mount, FR-95) holds the full-backup archives; both are kept apart from `proxy_conf`/`proxy_certs` so nginx never mounts anything containing secrets. `squid` is the app's egress proxy (FR-32) — all outbound HTTP/HTTPS goes through it via `HTTP_PROXY`/`HTTPS_PROXY`; the app degrades gracefully if squid is down.
- **The squid PID-file trap** (hit in production 2026-08-14, fixed here): squid runs in the foreground as PID 1 and writes `1` into `/run/squid.pid`, which lives in the container's writable layer — a layer a **restart reuses**. After a host reboot the next squid reads that file, finds PID 1 alive (itself), and exits with `FATAL: Squid is already running`; the restart policy then retries forever. It cost 418 restarts and ~7 h with every outbound feature dead (mail, Telegram, health probes, calendar import, package checks — and certificate renewal would have failed silently), and the app's only symptom was `fetch failed`. The entrypoint now runs `rm -f /run/squid.pid` first, so this cannot recur. **On a deployment still running the old entrypoint, `docker compose up -d --force-recreate squid` is the fix — `docker restart` reuses the same layer and cannot clear it.** The service has no healthcheck on purpose (see the compose comment: a TCP probe writes a log line per interval into the very access log this proxy exists to fill, and no ACL can filter it); `/admin/egress` in the app is the intended way to check egress.
- **MinIO (S3-compatible storage)**: backs the uploaded binaries — the rich-text editor's pasted images and the GeoIP `.mmdb` behind enrichment, FR-59 (`S3_ENDPOINT`/`S3_ACCESS_KEY_ID`/`S3_SECRET_ACCESS_KEY`/`S3_BUCKET` on `app`). Internal-only, never published; the app auto-creates the `siem-files` bucket on first upload — no init sidecar. Optional accelerator, same posture as squid/meilisearch: the app degrades gracefully if MinIO is down (image paste-upload stays disabled and GeoIP enrichment reports itself unavailable, nothing else breaks). Note the `.mmdb` also needs `BODY_SIZE_LIMIT` raised past adapter-node's 512 KB default — the compose file sets it.
- **Scheduler (FR-46, scheduled report delivery)**: the `scheduler` service runs the `ngmaibulat/usiem-scheduler` image (versioned in lockstep with the app image) — a thin Bun trigger that polls the app's `/api/scheduler/config` and fires due jobs via `/api/scheduler/run`; all real work (rendering PDFs, sending mail) happens inside the app. `SCHEDULER_TOKEN` in `.env` is optional — these two routes are only reachable over the internal compose network (nginx blocks `/api/scheduler/*` on the public listener), so no token is required for a normal deployment; set one for defense-in-depth.

### Gotchas

- **MariaDB replication is async, not synchronous** — a slave can briefly lag the master. This only matters if you're inspecting slave state directly (`SHOW SLAVE STATUS`) right after a write.
- **Nothing answering on 80/443? Check `docker compose ps` before anything else.** nginx resolves `app` once, at config-parse time, and exits if it cannot — which used to turn a slow database init into a crash loop that kept the proxy down for up to a further ~65s of restart backoff after the app was ready, and on one deploy did not clear on its own at all. nginx now waits for the name to resolve instead of starting into that, and carries a healthcheck so the state is visible without reading `docker compose logs nginx`. If you ever do find it `Restarting`, `docker compose up -d --force-recreate nginx` is the reliable fix.
- **A 502 on every request right after an update is a stale upstream address.** Same root cause as the gotcha above, different trigger. nginx resolves `app` once, at config-parse time, and never re-queries Docker's DNS — so when `docker compose up -d` replaces the app container (an image update, say), the app comes back on a new IP and nginx goes on proxying to the dead one. It is not negative caching and it does not time out; before this was handled it stayed 502 until someone restarted nginx by hand. The watcher in nginx's `command:` now has `getent hosts app` in the checksum it reloads on, so this clears itself within 15s, and `playbooks/deploy.yml` restarts nginx outright after a changed run so the Ansible path never waits at all. If you somehow hit it again, `docker compose restart nginx` is the fix — and note that neither the nginx healthcheck nor a plain `curl http://localhost/` will show you the problem, because port 80 answers the wizard's redirect without ever touching the upstream. Check `curl -k -o /dev/null -w '%{http_code}\n' https://localhost/`.

## TLS

Certificates are **not** taken from files in this repo: the wizard's TLS step writes `cert.pem` + `key.pem` into the `proxy_certs` volume shared with nginx (on first boot the app seeds a bootstrap HTTP-only config so the wizard is reachable on port 80 before any cert exists). To use an existing certificate instead, copy it into the running `app` container:

```bash
docker compose cp your-fullchain.pem app:/app/tls/cert.pem
docker compose cp your-privkey.pem  app:/app/tls/key.pem
```

nginx adopts it within 15s on its own — no `nginx -s reload` needed. A watcher in its `command:` checksums `app.conf`, the cert pair, and the address `app` resolves to, and reloads on any change, guarded by `nginx -t` so a file caught mid-write is never adopted.

There is no cert directory in this lab and nothing bind-mounts one: the wizard is the only way certificates reach nginx. For a quick local look before you have a certificate, plain HTTP on port 80 is the intended path — the bootstrap config serves the app there.

## Contents

| Path | Purpose |
|---|---|
| `docker-compose.yml` | Compose stack: nginx → app → mariadb master + 2 replicas (both planes) / redis / squid / meilisearch / minio / scheduler |
| `example.env` | Template for the lab's `.env` (`cp example.env .env`) |
| `mariadb/replication.cnf` | Config mounted into all three MariaDB nodes |
| `mariadb/init-master/01-init.sh` | One-time master init: control-plane database + `repl` replication user |
| `squid/squid.conf` | Egress-proxy config (FR-32) |

The legacy scripted deploy tooling lives at the repo root, [`../../scripts/`](../../scripts) — see there.

## Secrets

This repo is public. `.env` is **gitignored** — real values live only on the machines that need them. No TLS material lives in the repo at all: the wizard writes it straight into the `proxy_certs` volume on the host. The legacy docs/scripts use placeholders (`<prod-host>`, `<prod-user>`) for the same reason.
