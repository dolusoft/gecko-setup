#!/bin/sh
# Starts Gecko, also after a reboot (--enable-systemd): sh /opt/gecko/config/start-gecko.sh
# Needs a decrypted .env.

set -u

cd "$(dirname "$0")/.." || exit 1

infra() { docker compose -f docker-infra-compose.yml "$@"; }

start() {
    # Without postgres-backup: when it cannot start (BACKUP_DIR), compose stops and Gecko would stay down.
    infra config --services | grep -vx postgres-backup | xargs docker compose -f docker-infra-compose.yml up -d &&
        sleep 30 &&
        infra up -d --wait --wait-timeout 300 postgresql &&
        docker compose -f docker-gecko-compose.yml up -d
}

start
result=$?

if ! infra up -d --no-deps postgres-backup; then
    echo "WARNING: The daily database backup is NOT running. Check BACKUP_DIR in .env" >&2
fi
exit $result
