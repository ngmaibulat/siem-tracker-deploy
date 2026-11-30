# siem-tracker-deploy

Production / manual-QA deployment stack for **SIEM Source Onboarding Tracker** (app source lives in the separate `siem-tracker` repo). Organized as several independent **labs**, mirroring the app repo's `containers/` directory — each self-contained, running the published Docker image `ngmaibulat/usiem-tracker:latest` plus stock upstream images for every dependency (except MinIO, whose upstream images are gone — the labs run the community fork `pgsty/minio`). Nothing is built anywhere in this repo.

## Labs

| Lab | Mirrors (app repo) | Topology | App URL |
|---|---|---|---|
| [`labs/default/`](labs/default/README.md) | `containers/default` | nginx (TLS) → app → one MariaDB node (both planes) + Redis + Squid + Meilisearch + MinIO + Scheduler | https://localhost |
| [`labs/mariadb-master-slave/`](labs/mariadb-master-slave/README.md) | `containers/mariadb-master-slave` | same as `default`, but MariaDB master + 2 async replicas (binlog/GTID) | https://localhost |
| [`labs/mariadb-multimaster/`](labs/mariadb-multimaster/README.md) | `containers/mariadb-multimaster` | nginx (TLS) → app → 2-node circular MariaDB replication (binlog/GTID) + MinIO + Scheduler | https://localhost |
| [`labs/mariadb-galera/`](labs/mariadb-galera/README.md) | `containers/mariadb-galera` | nginx (TLS) → app → 3-node Galera cluster + MinIO + Scheduler | https://localhost |

`labs/default/` is the prod-shaped lab and the one to use for an actual deployment. Both database planes — domain `siem_source_tracker` and control `siem_source_tracker_control` — live on MariaDB in every lab; the app supports no other database. `labs/mariadb-master-slave/` was the production stack until production went to a single node, and is kept as a replication QA lab (same services as `default`, different container names). `labs/mariadb-multimaster/` and `labs/mariadb-galera/` are DB-topology-focused QA/exploration labs (no squid/Meilisearch). Bring any of the three up to poke at a specific replication/clustering behavior without touching your `labs/default/` deployment. No lab runs a mail catcher — one has no place here; every lab needs a real mail server, configured by the wizard (HTTP API) or at `/admin/smtp` (either transport). Every lab does run MinIO, backing the uploaded binaries — the rich-text editor's pasted images and the GeoIP `.mmdb` behind enrichment. Every lab fronts the app with its own nginx on host ports **80/443** (the only web entry point — the app publishes no ports; first load serves the setup wizard over HTTP, HTTPS works after the wizard's TLS step), so **only one lab can be up at a time**; every other published port (DB nodes) is distinct per lab.

## Deploy a lab

From inside the lab's own directory (there is no root-level compose file):

```bash
cd labs/default   # or labs/mariadb-master-slave / labs/mariadb-multimaster / labs/mariadb-galera
cp example.env .env
chmod 600 .env               # it holds secrets — keep it owner-readable only

docker compose pull                # fetch the published image
docker compose up -d               # bring the stack up (runs pending DB migrations first, automatically)
```

Then open the lab's App URL and follow the initial configuration wizard. The same two commands are also the update procedure. See each lab's own README for lab-specific notes (verify commands, recovery procedures, port tables).

## Deploy to a real host (`playbooks/`)

The same thing on a remote machine, over SSH, with Docker installed for you — Ansible, one host group, one entry point. It deploys **`labs/default` only**: the other labs are local QA environments, and a host can run exactly one stack anyway (every lab's nginx binds 80/443).

```bash
cd playbooks
cp inventory.example.txt inventory.txt   # then name your host in it
./deploy.sh                              # host baseline, then the stack
./deploy.sh update                       # the fast path for a new image
```

The lab tree is copied to `/opt/siem-source-tracker/` on the target, `.env` is templated there at mode 0600, and the stack is brought up with `pull: always` — which is the whole update mechanism, since the app migrates itself at startup. See [`playbooks/README.md`](playbooks/README.md).

## Legacy scripted deploy (`scripts/`)

A previous workflow — build + push the image from a dev machine, then deploy over SSH — still works, is specific to the `labs/default` lab, and is documented in [`scripts/DEPLOY.md`](scripts/DEPLOY.md). Superseded by the plain `docker compose pull && up -d` workflow above (and, for a remote host, by `playbooks/`); kept for now.

## Secrets

This repo is public. Each lab's `.env` (and `playbooks/inventory.txt`, `playbooks/secrets.yml`) are **gitignored** — real values live only on the machines that need them. Docs use placeholders (`<prod-host>`, `<prod-user>`) for the same reason.
