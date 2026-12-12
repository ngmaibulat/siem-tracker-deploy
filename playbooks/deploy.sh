#!/bin/sh
# The single entry point: every ansible call for this stack lives here.
#
# Exists so that "how do I ship this" has one answer rather than four commands in
# a README that drift out of date. Everything it does is a plain ansible-playbook
# invocation you can also run by hand — see usage() below.
set -eu

cd "$(dirname "$0")"

usage() {
    cat <<'EOF'
usage: ./deploy.sh [stage] [extra ansible-playbook args...]

stages:
  all        baseline, then deploy                                 (default)
  baseline   host hygiene only: packages, time, locale, prompt
  deploy     deploy or update the stack, including Docker itself
  update     the fast path: pull and restart, skip the Docker install
  rproxy     only ngm-rproxy on the host: install it, or upgrade to the latest build
             (deploy and update do this too, after the stack)
  backups    fetch the host's full backup archives into ../backups/<host>/
  check      dry run of both playbooks (--check --diff)

Anything after the stage is passed straight through to ansible-playbook, so the
usual flags work:

  ./deploy.sh deploy --limit siem.example.com
  ./deploy.sh update -v
  ./deploy.sh backups -e siem_backup_dest=/mnt/vault/siem
  ./deploy.sh baseline -e baseline_reboot_if_required=true
  ./deploy.sh deploy -e siem_app_url=https://siem.example.com
  ./deploy.sh deploy -e @secrets.yml --ask-vault-pass

env:
  SKIP_GALAXY=1   do not install collections first (offline runs)
EOF
}

# ansible-galaxy and ansible-playbook must be the SAME installation: a collection
# installed by one is invisible to the other when they come from different
# environments — a distro ansible on PATH next to a pipx or pyenv one is the
# usual way that happens, and the symptom is deploy.yml failing on
# community.docker.docker_compose_v2 immediately after a galaxy install that
# reported success.
require() {
    command -v "$1" >/dev/null 2>&1 && return 0
    echo "deploy.sh: $1 not found on PATH" >&2
    echo "  install ansible, or activate the environment that has it:" >&2
    echo "    pipx install --include-deps ansible" >&2
    echo "    pip install ansible" >&2
    exit 1
}

STAGE=all
if [ $# -gt 0 ]; then
    case "$1" in
        all | baseline | deploy | update | rproxy | backups | check)
            STAGE=$1
            shift
            ;;
        -h | --help | help)
            usage
            exit 0
            ;;
        -*) ;;                     # leading flag = no stage given
        *)
            echo "deploy.sh: unknown stage '$1'" >&2
            echo >&2
            usage >&2
            exit 2
            ;;
    esac
fi

require ansible-playbook

if [ ! -f inventory.txt ]; then
    echo "deploy.sh: no inventory.txt (it is gitignored — see inventory.example.txt)" >&2
    echo "    cp inventory.example.txt inventory.txt" >&2
    exit 1
fi

if [ "${SKIP_GALAXY:-0}" != "1" ]; then
    require ansible-galaxy
    echo "==> collections"
    ansible-galaxy collection install -r requirements.yml
fi

run() {
    echo
    echo "==> $*"
    ansible-playbook "$@"
}

case "$STAGE" in
    baseline) run baseline.yml "$@" ;;
    deploy) run deploy.yml "$@" ;;
    update) run deploy.yml --tags deploy,verify "$@" ;;
    rproxy) run rproxy.yml "$@" ;;
    # Deliberately NOT part of `all`: fetching copies credentials onto this
    # machine, which should be something you asked for, not something a deploy
    # does on the way past.
    backups) run fetch-backups.yml "$@" ;;
    check)
        run baseline.yml --check --diff "$@"
        run deploy.yml --check --diff "$@"
        ;;
    all)
        run baseline.yml "$@"
        run deploy.yml "$@"
        ;;
esac

echo
echo "==> done"
