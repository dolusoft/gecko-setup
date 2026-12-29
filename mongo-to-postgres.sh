#!/bin/sh
# Moves an existing Gecko install from MongoDB to PostgreSQL. Read "Moving an Install from MongoDB to PostgreSQL"
# in INSTALL.md first. Runs from a copy of this repository on the Gecko host, as root:
#
#   sh mongo-to-postgres.sh prepare    adds and starts PostgreSQL; the services keep running
#   sh mongo-to-postgres.sh check      looks for everything that would stop the transfer; writes nothing
#   sh mongo-to-postgres.sh switch     stops the services, copies the data, starts the PostgreSQL version
#   sh mongo-to-postgres.sh rollback   goes back to the MongoDB version
#
# MongoDB's data is never changed. Passwords are passed as environment variables, never as arguments.

set -eu

RELEASE_DIR=$(cd "$(dirname "$0")" && pwd)
INSTALL_DIR=/opt/gecko
INFRA_FILE=docker-infra-compose.yml
TOOL_DIR="$RELEASE_DIR/mongo-to-postgres"
TOOL_IMAGE=mcr.microsoft.com/dotnet/aspnet:10.0-alpine
RECREATE_DATABASE=0
YES=0

usage() {
    cat <<EOF
Usage: sh mongo-to-postgres.sh prepare|check|switch|rollback [OPTIONS]

  --install-dir DIR      Gecko's directory (default: /opt/gecko)
  --infra-file NAME      The infrastructure file this install is based on (default: docker-infra-compose.yml);
                         docker-infra-hdd-compose.yml or docker-infra-compose-mounted.yml for the HDD variants
  --tool DIR             The published transfer tool (default: mongo-to-postgres/ next to this script)
  --recreate-database    With switch: delete what an earlier try left in PostgreSQL
  -y, --yes              Do not ask for confirmation
EOF
}

info() { printf '%s\n' "$1"; }

die() {
    printf 'ERROR: %s\n' "$1" >&2
    exit 1
}

# What a cancelled command has already done.
DONE_SO_FAR="nothing was changed"

confirm() {
    [ "$YES" -eq 1 ] && return
    printf '%s [y/N] ' "$1"
    read -r _answer
    [ "$_answer" = y ] || [ "$_answer" = Y ] || die "Cancelled; $DONE_SO_FAR"
}

infra() { docker compose -f docker-infra-compose.yml "$@"; }
apps() { docker compose -f docker-gecko-compose.yml "$@"; }

# Under its final name only when it is complete: a full disk leaves the earlier file as it was. Readable by everybody
# whatever root's umask is, because a container such as the telemetry collector does not run as root.
replace_file() {
    cp "$1" "$2.new" || die "$2 could not be written"
    chmod 644 "$2.new"
    mv "$2.new" "$2" || die "$2 could not be written"
}

runs_on_postgres() {
    grep -Eq '^[[:space:]]*image:.*/coreapi:[^[:space:]]*-pg' "$1"
}

require_install() {
    [ "$(id -u)" -eq 0 ] || die "Run this as root"
    [ -f "$INSTALL_DIR/docker-gecko-compose.yml" ] || die "No Gecko install in $INSTALL_DIR (--install-dir)"
    [ "$RELEASE_DIR" != "$INSTALL_DIR" ] || die "Run this from a copy of the new release outside $INSTALL_DIR"
    [ -f "$INSTALL_DIR/.env" ] || die "$INSTALL_DIR/.env is missing"
    if head -n 1 "$INSTALL_DIR/.env" | grep -q '^[$]ANSIBLE_VAULT'; then
        die "$INSTALL_DIR/.env is encrypted; run 'ansible-vault decrypt $INSTALL_DIR/.env' first"
    fi
    cd "$INSTALL_DIR"
    SAVED="$INSTALL_DIR/before-postgres"
}

require_prepared() {
    [ -f "$SAVED/docker-gecko-compose.yml" ] || die "Run 'prepare' first"
}

require_not_switched() {
    [ ! -f "$SAVED/switched" ] || die "The data was already copied to PostgreSQL ($(cat "$SAVED/switched")). Only 'switch', to start the services, and 'rollback' are possible"
}

require_mongodb() {
    docker exec mongodb true || die "The mongodb container is not running"
}

require_tool() {
    [ -f "$TOOL_DIR/Dev.MongoToPostgres.dll" ] || die "The transfer tool is not in $TOOL_DIR (--tool)"
}

# The PostgreSQL version stops at start with any other character.
require_allowed_password() {
    if docker exec mongodb printenv MONGO_INITDB_ROOT_PASSWORD | LC_ALL=C grep -q '[^A-Za-z0-9._~!-]'; then
        die "SERVICE_PASSWORD contains a character that the new version does not accept. Allowed are letters, digits and - _ . ~ !
Nothing was changed. Change it first, see 'Changing SERVICE_PASSWORD' in INSTALL.md"
    fi
}

# Compose accepts "export NAME=..." and spaces around "=", this script and gecko-setup.sh do not. Taking such a key for a
# missing one would add a second key, and a malformed key stops the services.
require_usable_encryption_key() {
    if grep -Eq '^[[:space:]]*(export[[:space:]]+)?DATA_ENCRYPTION_KEY[[:space:]]*=[[:space:]]*["'\'']?[A-Za-z0-9+/]' .env &&
        ! grep -Eq '^DATA_ENCRYPTION_KEY=["'\'']?[A-Za-z0-9+/]{43}=["'\'']?[[:space:]]*$' .env; then
        die "DATA_ENCRYPTION_KEY in $INSTALL_DIR/.env cannot be read. Write it as DATA_ENCRYPTION_KEY=\"<key>\", without spaces or 'export'; the key is 32 bytes in Base64"
    fi
}

show_difference() {
    without_comments "$1" > "$SAVED/compare.old"
    without_comments "$2" > "$SAVED/compare.new"
    info "What changes in $3 (- installed, + new), without comments:"
    diff -U 2 "$SAVED/compare.old" "$SAVED/compare.new" | tail -n +3
    rm -f "$SAVED/compare.old" "$SAVED/compare.new"
}

without_comments() {
    sed 's/\r$//; /^[[:space:]]*#/d; /^[[:space:]]*$/d' "$1"
}

# The file as compose reads it, passwords included.
read_compose() {
    rm -f "$SAVED/config.tmp"
    (umask 077 && : > "$SAVED/config.tmp")
    # Compose needs the key only to read the file; switch may add it later.
    DATA_ENCRYPTION_KEY=unused docker compose --project-directory "$INSTALL_DIR" -f "$1" config > "$SAVED/config.tmp"
}

# One line for each volume with its settings.
volume_definitions() {
    read_compose "$1" || return 1
    awk '/^[^ ]/ { inside = ($1 == "volumes:"); next }
         inside && /^  [^ ]/ { if (line != "") print line; line = "" }
         inside { line = line $0 }
         END { if (line != "") print line }' "$SAVED/config.tmp"
}

# "service NAME" for each service and "port NAME HOST-PORT->CONTAINER-PORT/PROTOCOL ADDRESS" for each published port.
published_ports() {
    read_compose "$1" || return 1
    awk '
        function flush() { if (target != "") print "port", service, published "->" target "/" protocol, address; target = "" }
        { gsub(/"/, "") }
        /^[^ ]/ { flush(); inside = ($1 == "services:"); next }
        !inside { next }
        /^  [^ ]/ { flush(); service = $1; sub(/:$/, "", service); print "service", service; ports = 0; next }
        /^    [^ ]/ { flush(); ports = ($1 == "ports:"); next }
        !ports { next }
        $1 == "-" { flush(); published = address = protocol = ""; $1 = ""; $0 = $0 }
        $1 == "target:" { target = $2 }
        $1 == "published:" { published = $2 }
        $1 == "protocol:" { protocol = $2 }
        $1 == "host_ip:" { address = $2 }
        END { flush() }' "$SAVED/config.tmp"
}

# A port that the operator changed in the installed file only would silently go back to the default. A service that is
# only in one of the files is not a change.
confirm_ports() {
    published_ports "$1" > "$SAVED/ports.old" || die "$1 cannot be read; nothing was changed"
    published_ports "$2" > "$SAVED/ports.new" || die "$2 cannot be read; nothing was changed"
    _changed=$(awk '
        NR == FNR { old[$0]; if ($1 == "service") in_old[$2]; next }
        { new[$0]; if ($1 == "service") in_new[$2] }
        END {
            for (line in old) { split(line, part, " "); if (!(line in new) && part[2] in in_new) print "  - " substr(line, 6) }
            for (line in new) { split(line, part, " "); if (!(line in old) && part[2] in in_old) print "  + " substr(line, 6) }
        }' "$SAVED/ports.old" "$SAVED/ports.new" | sort -k 2)
    rm -f "$SAVED/config.tmp" "$SAVED/ports.old" "$SAVED/ports.new"
    [ -n "$_changed" ] || return 0
    info "PUBLISHED PORTS THAT CHANGE (- installed, + new):"
    info "$_changed"
    [ "$YES" -eq 0 ] || die "With -y the ports must not change. Put your ports in $3, or run this without -y. Nothing was stopped"
}

# postgres-backup would stop at start with a wrong value.
require_backup_settings() {
    read_compose "$1" || die "$1 cannot be read; nothing was changed"
    _time=$(awk '$1 == "BACKUP_TIME:" { gsub(/["\047]/, ""); print $2 }' "$SAVED/config.tmp")
    _days=$(awk '$1 == "BACKUP_KEEP_DAYS:" { gsub(/["\047]/, ""); print $2 }' "$SAVED/config.tmp")
    rm -f "$SAVED/config.tmp"
    printf '%s\n' "$_time" | grep -Eq '^([01]?[0-9]|2[0-3]):[0-5][0-9]$' \
        || die "BACKUP_TIME in $INSTALL_DIR/.env must be a time such as 02:30, not '$_time'. Nothing was stopped"
    printf '%s\n' "$_days" | grep -Eq '^[0-9]+$' \
        || die "BACKUP_KEEP_DAYS in $INSTALL_DIR/.env must be a number of days, not '$_days'. Nothing was stopped"
}

# With other volume settings a later "up" offers to create the volumes again, without their data.
require_same_volumes() {
    _current=docker-infra-compose.yml
    if [ -f "$SAVED/docker-infra-compose.yml" ]; then
        _current="$SAVED/docker-infra-compose.yml"
    fi
    volume_definitions "$_current" > "$SAVED/volumes.old" || die "$_current cannot be read; nothing was changed"
    volume_definitions "$RELEASE_DIR/$INFRA_FILE" > "$SAVED/volumes.new" \
        || die "$INFRA_FILE does not work with $INSTALL_DIR/.env; nothing was changed"
    _lost=$(awk 'NR == FNR { new[$0]; next } !($0 in new)' "$SAVED/volumes.new" "$SAVED/volumes.old")
    rm -f "$SAVED/config.tmp" "$SAVED/volumes.old" "$SAVED/volumes.new"
    [ -z "$_lost" ] || die "$INFRA_FILE does not have these volumes of the install, or not with the same settings:
$_lost
Nothing was changed. Choose the file this install is based on with --infra-file, or correct $RELEASE_DIR/$INFRA_FILE"
}

prepare() {
    [ -f "$RELEASE_DIR/$INFRA_FILE" ] || die "$RELEASE_DIR/$INFRA_FILE does not exist"
    mkdir -p "$SAVED"
    chmod 700 "$SAVED"
    require_same_volumes
    require_backup_settings "$RELEASE_DIR/$INFRA_FILE"
    show_difference "$INSTALL_DIR/docker-infra-compose.yml" "$RELEASE_DIR/$INFRA_FILE" docker-infra-compose.yml
    show_difference config/otel-collector-config.yml "$RELEASE_DIR/config/otel-collector-config.yml" config/otel-collector-config.yml
    confirm_ports docker-infra-compose.yml "$RELEASE_DIR/$INFRA_FILE" "$RELEASE_DIR/$INFRA_FILE"
    confirm "Your own changes must be in these files in $RELEASE_DIR. Add PostgreSQL and restart the telemetry collector?"

    if [ ! -f "$SAVED/docker-infra-compose.yml" ]; then
        replace_file config/otel-collector-config.yml "$SAVED/otel-collector-config.yml"
        replace_file docker-infra-compose.yml "$SAVED/docker-infra-compose.yml"
    fi
    save_mongo_version

    mkdir -p config/postgres
    chmod 755 config/postgres
    replace_file "$RELEASE_DIR/config/postgres/backup.sh" config/postgres/backup.sh
    replace_file "$RELEASE_DIR/config/start-gecko.sh" config/start-gecko.sh
    replace_file "$RELEASE_DIR/$INFRA_FILE" docker-infra-compose.yml
    # A bind-mounted volume needs its directory.
    sed -n 's/^ *device: \(.*postgres-data\)[[:space:]]*$/\1/p' docker-infra-compose.yml | while read -r _dir; do
        mkdir -p "$_dir"
    done

    infra up -d --wait --wait-timeout 300 postgresql
    use_new_collector_config
    info "PostgreSQL is running. Next: check"
}

# The new file sends a failed database backup to the topic that the alert rule reads.
use_new_collector_config() {
    _collector=$(infra ps -q otelcollector)
    replace_file "$RELEASE_DIR/config/otel-collector-config.yml" config/otel-collector-config.yml
    if [ -z "$_collector" ] || restart_collector; then
        return
    fi

    docker logs --tail 5 "$_collector" >&2
    replace_file "$SAVED/otel-collector-config.yml" config/otel-collector-config.yml
    if restart_collector; then
        die "PostgreSQL is running, but the telemetry collector does not run with the new configuration (its log is above).
It runs with the earlier one again. Correct $RELEASE_DIR/config/otel-collector-config.yml, then run 'prepare' again"
    fi
    die "PostgreSQL is running, but the telemetry collector does not run, neither with the new nor with the earlier
configuration, which is in place again. Gecko's logs and metrics are not stored. Look at: docker logs otel-collector"
}

# "restart: always" hides a container that stops at once; the number of its restarts does not.
restart_collector() {
    infra restart otelcollector || return 1
    sleep 15
    [ "$(docker inspect -f '{{.State.Running}} {{.RestartCount}}' "$_collector")" = "true 0" ]
}

# The file that 'rollback' starts again. Taken anew by each command, so later changes to the install are in it.
save_mongo_version() {
    if ! runs_on_postgres docker-gecko-compose.yml; then
        replace_file docker-gecko-compose.yml "$SAVED/docker-gecko-compose.yml"
    fi
}

# The new file, on the channel (staging, rc or latest) of the install. A tag that was changed in the release copy stays.
write_new_version() {
    awk '
        { sub(/\r$/, ""); name = ""; tag = "" }
        $1 == "image:" && $2 ~ /dolusoftcomp\// {
            image = $2
            gsub(/["\047]/, "", image)
            name = image; sub(/:[^:]*$/, "", name); sub(/.*\//, "", name)
            tag = image; sub(/.*:/, "", tag)
        }
        NR == FNR { if (name != "") installed[name] = tag; next }
        FNR == 1 && installed["coreapi"] !~ /^(staging|rc|latest)$/ { bad = "coreapi:" installed["coreapi"]; exit }
        name != "" && (tag == "rc" || tag == "rc-pg") {
            channel = (name in installed) ? installed[name] : installed["coreapi"]
            if (tag == "rc-pg") {
                if (channel !~ /^(staging|rc|latest)$/) { bad = name ":" channel; exit }
                channel = channel "-pg"
            }
            sub(/:rc(-pg)?/, ":" channel)
        }
        { print }
        END {
            if (bad != "") {
                print bad > "/dev/stderr"
                exit 1
            }
        }' "$SAVED/docker-gecko-compose.yml" "$RELEASE_DIR/docker-gecko-compose.yml" > "$SAVED/new-version.yml" \
        || die "The image above is not on the staging, rc or latest tag, so its PostgreSQL version is not known. Nothing was changed.
Move it to one of these tags in $INSTALL_DIR/docker-gecko-compose.yml and start it once"
}

# Runs in the database network, because PostgreSQL publishes no port.
transfer() {
    _network=$(docker inspect -f '{{range $name, $_ := .NetworkSettings.Networks}}{{println $name}}{{end}}' mongodb | head -n 1)
    SERVICE_PASSWORD=$(docker exec mongodb printenv MONGO_INITDB_ROOT_PASSWORD)
    export SERVICE_PASSWORD
    mkdir -p "$SAVED/reports"
    docker run --rm --name gecko-mongo-to-postgres --network "$_network" -e SERVICE_PASSWORD \
        -v "$TOOL_DIR:/tool:ro" -v "$SAVED/reports:/reports" \
        "$TOOL_IMAGE" dotnet /tool/Dev.MongoToPostgres.dll "$1" --report /reports
}

# Everything that can be known while the services still run.
check() {
    require_usable_encryption_key
    save_mongo_version
    write_new_version
    confirm_ports "$SAVED/docker-gecko-compose.yml" "$SAVED/new-version.yml" "$RELEASE_DIR/docker-gecko-compose.yml"
    require_backup_settings docker-infra-compose.yml
    _others=$(other_app_containers)
    [ -z "$_others" ] || info "NOTE: These containers run a Gecko image but are not in docker-gecko-compose.yml. Stop them before 'switch': $_others"
    mongo_dump --db admin --collection system.version > /dev/null || die "A MongoDB backup is not possible. Nothing was stopped"
    transfer check || die "Solve the problems above and run '$COMMAND' again; if PostgreSQL already has rows, use 'switch --recreate-database'.
Nothing was stopped. The report is in $SAVED/reports"
}

# Added once and then kept: another key would make the secrets saved with it unreadable.
add_encryption_key() {
    if ! grep -q '^DATA_ENCRYPTION_KEY=.*[A-Za-z0-9]' .env; then
        (umask 077 && : > .env.new)
        sed '/^DATA_ENCRYPTION_KEY=/d' .env > .env.new
        printf '\nDATA_ENCRYPTION_KEY="%s"\n' "$(head -c 32 /dev/urandom | base64)" >> .env.new
        mv .env.new .env
        info "Added DATA_ENCRYPTION_KEY to .env. Keep a copy apart from the database backup"
    fi
}

# The updater can recreate a container outside the compose file, so look at the containers themselves. Their configured
# image, because "docker ps" shows only an id once the tag has moved to a newer image.
app_containers() {
    docker ps -q "$@" | while read -r _id; do
        docker inspect -f '{{.Name}} {{.Config.Image}}' "$_id"
    done | sed -n '/dolusoftcomp\/\(minio\|mc\):/d; s/^\/\([^ ]*\) .*dolusoftcomp\/.*/\1/p'
}

# A service that runs from a compose file of its own, for example AgentHub. This script does not stop it, and the copy
# cannot start while it is connected to MongoDB. By container name, because the updater can recreate a container.
other_app_containers() {
    read_compose docker-gecko-compose.yml || die "docker-gecko-compose.yml cannot be read; nothing was changed"
    { sed -n 's/^    container_name: *//p' "$SAVED/config.tmp"; apps ps -a --format '{{.Names}}'; } > "$SAVED/own-containers"
    rm -f "$SAVED/config.tmp"
    app_containers "$@" | grep -vxF -f "$SAVED/own-containers" | tr '\n' ' '
    rm -f "$SAVED/own-containers"
}

# Before anything is stopped: found later, it would leave Gecko down until somebody stops it.
require_no_other_apps() {
    _others=$(other_app_containers)
    [ -z "$_others" ] || die "These containers run a Gecko image but are not in $INSTALL_DIR/docker-gecko-compose.yml: $_others
Stop them first, and start them again afterwards with the version that belongs to the database. Nothing was stopped"
    _others=$(other_app_containers --all)
    [ -z "$_others" ] || info "These stopped containers are not in docker-gecko-compose.yml but run a Gecko image. They will be REMOVED: $_others"
}

stop_apps() {
    # First, so that it does not start one of the others again.
    apps stop updater
    apps stop
    # Docker can list a container as running for a moment after compose reported it as stopped.
    _tries=0
    while _running=$(app_containers | tr '\n' ' '); [ -n "$_running" ]; do
        _tries=$((_tries + 1))
        [ "$_tries" -lt 15 ] || die "Still running, stop them with 'docker stop': $_running"
        sleep 1
    done
}

# "restart: always" starts a stopped container again after a reboot, and it would write to its own database.
remove_apps() {
    app_containers --all | while read -r _name; do
        docker rm "$_name" > /dev/null
    done
}

# mongodump takes a password only as an argument or from a file; in YAML single quotes only ' is special.
mongo_dump() {
    docker exec -i mongodb sh -s -- "$@" <<'EOF'
umask 077
trap 'rm -f /tmp/mongodump.yml' EXIT
printf "password: '%s'\n" "$(printf '%s' "$MONGO_INITDB_ROOT_PASSWORD" | sed "s/'/''/g")" > /tmp/mongodump.yml
mongodump --quiet --config /tmp/mongodump.yml --username "$MONGO_INITDB_ROOT_USERNAME" \
    --authenticationDatabase admin --archive --gzip "$@" < /dev/null
EOF
}

backup_mongo() {
    _dump="$SAVED/mongo-$(date -u +%Y%m%dT%H%M%SZ).archive.gz"
    info "Backing up MongoDB to $_dump"
    (umask 077 && : > "$SAVED/mongo.partial")
    mongo_dump > "$SAVED/mongo.partial" || die "The MongoDB backup failed"
    mv "$SAVED/mongo.partial" "$_dump"
}

set_mongo_expiry() {
    # In a container of its own: mongosh counts against the memory limit of the container it runs in, and MongoDB gets
    # killed when that limit is small.
    MONGO_INITDB_ROOT_USERNAME=$(docker exec mongodb printenv MONGO_INITDB_ROOT_USERNAME) \
    MONGO_INITDB_ROOT_PASSWORD=$(docker exec mongodb printenv MONGO_INITDB_ROOT_PASSWORD) \
        docker run --rm --network container:mongodb -e MONGO_INITDB_ROOT_USERNAME -e MONGO_INITDB_ROOT_PASSWORD \
        "$(docker inspect -f '{{.Config.Image}}' mongodb)" mongosh --quiet --nodb --eval '
        const user = encodeURIComponent(process.env.MONGO_INITDB_ROOT_USERNAME);
        const password = encodeURIComponent(process.env.MONGO_INITDB_ROOT_PASSWORD);
        const admin = connect("mongodb://" + user + ":" + password + "@127.0.0.1/admin");
        admin.adminCommand({ setParameter: 1, ttlMonitorEnabled: '"$1"' });' >/dev/null
}

# In the PostgreSQL volume: its data is what Gecko uses. gecko-setup.sh looks for it when an install finds the volumes of
# both databases.
IN_USE_MARK=/var/lib/postgresql/data/gecko-uses-this-database

recreate_database() {
    _exists=$(docker exec postgresql psql -U gecko -d postgres -Atc "SELECT 1 FROM pg_database WHERE datname = 'gecko'")
    if [ -n "$_exists" ]; then
        _dump="$SAVED/postgres-$(date -u +%Y%m%dT%H%M%SZ).dump"
        info "Backing up PostgreSQL to $_dump"
        (umask 077 && : > "$SAVED/postgres.partial")
        docker exec postgresql pg_dump -U gecko --format=custom gecko > "$SAVED/postgres.partial" \
            || die "The PostgreSQL backup failed; nothing was changed"
        mv "$SAVED/postgres.partial" "$_dump"
        docker exec postgresql dropdb -U gecko --maintenance-db=postgres gecko
        DONE_SO_FAR="the PostgreSQL database was emptied (its backup: $_dump), nothing else was changed"
    fi
    docker exec postgresql createdb -U gecko --maintenance-db=postgres gecko
}

switch() {
    if [ "$RECREATE_DATABASE" -eq 1 ]; then
        confirm "This deletes everything in the PostgreSQL database, after a backup. MongoDB is not touched. Continue?"
        # Before the check, which stops at rows that are already there.
        recreate_database
    fi
    info "Checking once more before anything is stopped"
    check
    show_difference "$SAVED/docker-gecko-compose.yml" "$SAVED/new-version.yml" docker-gecko-compose.yml
    require_no_other_apps
    confirm "Your own changes must be in $RELEASE_DIR/docker-gecko-compose.yml. This stops Gecko until the data is copied. Continue?"
    add_encryption_key
    info "Pulling the new images"
    docker compose --project-directory "$INSTALL_DIR" -f "$SAVED/new-version.yml" pull

    info "Stopping the services"
    trap explain_unfinished_switch EXIT
    trap 'exit 130' HUP INT TERM
    stop_apps
    backup_mongo
    # MongoDB deletes expired records by itself; during the copy that would look like a service still writing.
    EXPIRY_IS_OFF=1
    set_mongo_expiry false
    transfer run || die "The transfer stopped. The report is in $SAVED/reports"

    remove_apps
    docker exec --user postgres postgresql touch "$IN_USE_MARK"
    date -u +%Y-%m-%dT%H:%M:%SZ > "$SAVED/switched"
    trap - EXIT HUP INT TERM
    start_postgres_version
}

EXPIRY_IS_OFF=0

explain_unfinished_switch() {
    if [ "$EXPIRY_IS_OFF" -eq 1 ]; then
        set_mongo_expiry true || info "WARNING: MongoDB does not delete expired records until its container restarts"
    fi
    info "The switch did not finish. Gecko's services are stopped; the data in MongoDB is unchanged. Either"
    info "  solve the problem above and run 'switch' again, with --recreate-database if it says that PostgreSQL"
    info "  already has rows, or"
    info "  run 'rollback' to start the MongoDB version again"
}

# Also the way on when an earlier 'switch' copied the data but could not start everything.
start_postgres_version() {
    if ! runs_on_postgres docker-gecko-compose.yml; then
        replace_file "$SAVED/new-version.yml" docker-gecko-compose.yml
    fi
    info "Starting the PostgreSQL version"
    apps up -d || die "The data is in PostgreSQL, but not every service started. MongoDB is unchanged. Look at
  docker compose -f $INSTALL_DIR/docker-gecko-compose.yml ps -a
  docker logs coreapi
then run 'switch' again, which now only starts the services, or 'rollback'"
    info "Gecko runs on PostgreSQL. Everybody has to sign in again"

    if ! infra up -d --no-deps postgres-backup; then
        info "WARNING: The daily database backup is NOT running. Correct the error above (BACKUP_DIR in $INSTALL_DIR/.env?), then run"
        info "  docker compose -f $INSTALL_DIR/docker-infra-compose.yml up -d postgres-backup"
    fi

    for _unit in /etc/systemd/system/gecko.service /etc/init.d/gecko; do
        if [ -f "$_unit" ] && ! grep -q start-gecko.sh "$_unit"; then
            info "$_unit was made by an earlier version. Let it start Gecko with: sh $INSTALL_DIR/config/start-gecko.sh (see INSTALL.md)"
        fi
    done
}

rollback() {
    require_no_other_apps
    confirm "This starts the MongoDB version again. What was saved since the switch stays behind in PostgreSQL. Continue?"
    trap explain_unfinished_rollback EXIT
    trap 'exit 130' HUP INT TERM
    stop_apps
    remove_apps
    docker exec postgresql rm -f "$IN_USE_MARK" \
        || info "WARNING: PostgreSQL's volume is still marked as in use. If you uninstall Gecko, do not keep this volume"
    # It would go on saving the old copy.
    infra rm --stop --force postgres-backup || info "WARNING: postgres-backup could not be removed; it saves a database that is not in use"
    rm -f "$SAVED/switched"
    if runs_on_postgres docker-gecko-compose.yml; then
        replace_file "$SAVED/docker-gecko-compose.yml" docker-gecko-compose.yml
    fi
    set_mongo_expiry true
    apps up -d
    trap - EXIT HUP INT TERM
    info "Gecko runs on MongoDB. The next 'switch' needs --recreate-database if data was already copied"
}

explain_unfinished_rollback() {
    info "The rollback did not finish, so not all of Gecko's services run. Solve the problem above and run 'rollback' again"
}

COMMAND="${1:-}"
[ $# -eq 0 ] || shift
while [ $# -gt 0 ]; do
    case "$1" in
        --install-dir) INSTALL_DIR="$2"; shift 2 ;;
        --infra-file) INFRA_FILE="$2"; shift 2 ;;
        --tool) TOOL_DIR=$(cd "$2" && pwd); shift 2 ;;
        --recreate-database) RECREATE_DATABASE=1; shift ;;
        -y|--yes) YES=1; shift ;;
        *) usage; exit 1 ;;
    esac
done

case "$COMMAND" in
    prepare|check|switch|rollback) require_install ;;
    *) usage; exit 1 ;;
esac

if [ "$COMMAND" = switch ] && [ -f "$SAVED/switched" ]; then
    [ "$RECREATE_DATABASE" -eq 0 ] || die "The data was already copied to PostgreSQL. To copy it again, run 'rollback' first"
    info "The data was already copied to PostgreSQL ($(cat "$SAVED/switched"))"
    start_postgres_version
    exit
fi

require_mongodb
case "$COMMAND" in
    prepare) require_not_switched; require_allowed_password; prepare ;;
    check) require_prepared; require_not_switched; require_tool; require_allowed_password; check; info "No problems found. Next: switch" ;;
    switch) require_prepared; require_tool; require_allowed_password; switch ;;
    rollback) require_prepared; rollback ;;
esac
