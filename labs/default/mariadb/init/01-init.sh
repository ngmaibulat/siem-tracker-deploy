#!/bin/sh
set -e

# Runs ONCE on a fresh data volume (docker-entrypoint-initdb.d), after the
# official mariadb image's own env-var bootstrap (MARIADB_DATABASE /
# MARIADB_USER / MARIADB_PASSWORD on the mariadb service in docker-compose.yml)
# has already created siem_source_tracker and granted the `siem` user full
# rights on it. This script adds the control-plane database the app derives
# from DB_MARIADB_URL (`<base>_control`) and the same rights on it.
#
# Never runs on an existing volume — an install that predates the single-node
# layout already has both databases from its old init-master script.
mariadb -uroot -p"$MARIADB_ROOT_PASSWORD" <<-EOSQL
	CREATE DATABASE IF NOT EXISTS siem_source_tracker_control;
	GRANT ALL PRIVILEGES ON siem_source_tracker_control.* TO 'siem'@'%';
	FLUSH PRIVILEGES;
EOSQL
