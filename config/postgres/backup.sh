#!/bin/sh
# Daily backup of the PostgreSQL database, run by the postgres-backup container:
#
#   docker exec postgres-backup sh /backup.sh now              back up at once
#   docker exec postgres-backup sh /backup.sh list             show the backups
#   docker exec postgres-backup sh /backup.sh restore FILE     replace the database, see INSTALL.md
#
# "run" is the container's main process and "check" its health check.
# libpq takes the password from PGPASSWORD, so it is never an argument.

set -eu
umask 077

BACKUP_DIR=/backups
RESTORING=gecko_restoring
REPLACED=gecko_before_restore
# However old they are: after a reinstall or a wrong clock the old backups can be the only good ones.
ALWAYS_KEPT=14

BACKUP_TIME="${BACKUP_TIME:-02:30}"
BACKUP_KEEP_DAYS="${BACKUP_KEEP_DAYS:-14}"
BACKUP_MAX_AGE_HOURS="${BACKUP_MAX_AGE_HOURS:-26}"
BACKUP_RETRY_SECONDS="${BACKUP_RETRY_SECONDS:-900}"

log() {
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1"
}

die() {
    log "ERROR: $1" >&2
    exit 1
}

# Sends the failure to Gecko's own logs. AlertApi's rule gecko-postgres-backup-failed matches the attributes, the severity
# and the texts "backup failed" and "No successful ... backup": do not change them on one side only.
report_failure() {
    log "ERROR: $1" >&2
    # Shortened: wget gets the text as an argument, and Linux limits one argument to 128 KB.
    _text=$(printf '%s' "$1" | tr '\n\t' '  ' | tr -cd '\040-\176' | head -c 4000 | sed 's/\\/\\\\/g; s/"/\\"/g')
    _json='{"resourceLogs":[{"resource":{"attributes":[
        {"key":"service.name","value":{"stringValue":"gecko.postgres-backup"}},
        {"key":"service.namespace","value":{"stringValue":"gecko"}},
        {"key":"service.machine_name","value":{"stringValue":"postgres-backup"}},
        {"key":"log.type","value":{"stringValue":"log"}}]},
        "scopeLogs":[{"logRecords":[{"timeUnixNano":"'$(date +%s)'000000000",
        "severityNumber":17,"severityText":"Error","body":{"stringValue":"'$_text'"}}]}]}]}'
    if ! wget -q -T 10 -O /dev/null --header 'Content-Type: application/json' \
        --post-data "$_json" "$OTLP_LOGS_URL"; then
        log "The failure could not be sent to $OTLP_LOGS_URL" >&2
    fi
}

# The time in a file, 0 when there is none.
saved_time() {
    _time=0
    if [ -f "$1" ]; then
        _time=$(cat "$1")
    fi
    case "$_time" in
        ''|*[!0-9]*) _time=0 ;;
    esac
    # A time in the future comes from a clock that was wrong; believing it would stop the backups.
    if [ "$_time" -gt "$(date +%s)" ]; then
        _time=0
    fi
    echo "$_time"
}

# Due when nothing succeeded since the last BACKUP_TIME. A host that was off at that time catches up.
is_due() {
    _scheduled=$(date -u -d "$(date -u +%Y-%m-%d) $BACKUP_TIME" +%s)
    if [ "$_scheduled" -gt "$(date +%s)" ]; then
        _scheduled=$((_scheduled - 86400))
    fi
    [ "$(saved_time "$BACKUP_DIR/.last-success")" -lt "$_scheduled" ]
}

# One backup or restore at a time. The lock goes away with the process.
open_lock() {
    exec 9>"$BACKUP_DIR/.lock"
}

# Errors are checked one by one: "set -e" has no effect in a function whose result is tested.
backup() (
    open_lock
    flock 9 || exit 1
    _partial="$BACKUP_DIR/.partial"
    _file="gecko-$(date -u +%Y%m%dT%H%M%SZ).dump"
    rm -f "$_partial"

    # Limited, so that a waiting pg_dump does not hold up a migration.
    pg_dump --format=custom --lock-wait-timeout=60s --file="$_partial" || { rm -f "$_partial"; exit 1; }
    # Reads all of it back, so a damaged file does not count as a backup.
    pg_restore --file=/dev/null "$_partial" || { rm -f "$_partial"; exit 1; }
    mv "$_partial" "$BACKUP_DIR/$_file" || exit 1
    date +%s > "$BACKUP_DIR/.last-success" || exit 1
    log "Backup $_file is complete ($(stat -c %s "$BACKUP_DIR/$_file") bytes)"

    # Only after a success: while backups fail, the old ones stay.
    find "$BACKUP_DIR" -maxdepth 1 -name 'gecko-*.dump' | sort -r | tail -n "+$((ALWAYS_KEPT + 1))" | while read -r _old; do
        find "$_old" -mtime "+$BACKUP_KEEP_DAYS" -delete
    done || log "Old backups could not be deleted" >&2
)

backup_or_report() {
    if _output=$(backup 2>&1); then
        printf '%s\n' "$_output"
    else
        report_failure "The PostgreSQL backup failed: $_output"
        return 1
    fi
}

# For a problem that is found again every few minutes. The time is kept in the container, not in BACKUP_DIR, which can be
# the problem.
report_hourly() {
    if [ $(( $(date +%s) - $(saved_time /tmp/last-report) )) -ge 3600 ]; then
        date +%s > /tmp/last-report
        report_failure "$1"
    else
        log "ERROR: $1" >&2
    fi
}

check() {
    _last=$(saved_time "$BACKUP_DIR/.last-success")
    if [ "$_last" -eq 0 ]; then
        # A new install is not overdue before its first backup had its chance.
        _last=$(saved_time "$BACKUP_DIR/.first-start")
    fi
    _age=$(( $(date +%s) - _last ))
    if [ "$_age" -gt $((BACKUP_MAX_AGE_HOURS * 3600)) ]; then
        # Also from here: a backup that hangs never reports a failure.
        report_hourly "No successful PostgreSQL backup in the last $BACKUP_MAX_AGE_HOURS hours"
        exit 1
    fi
    echo "Last successful backup, or first start: $((_age / 3600)) hours ago"
}

# Docker starts the container again and again, so once an hour is enough here too.
stop_with_wrong_setting() {
    report_hourly "The PostgreSQL backup failed: $1"
    exit 1
}

run() {
    trap 'exit 0' TERM INT
    date -u -d "2026-01-01 $BACKUP_TIME" +%s >/dev/null 2>&1 || stop_with_wrong_setting "BACKUP_TIME must be a time such as 02:30"
    case "$BACKUP_KEEP_DAYS" in
        ''|*[!0-9]*) stop_with_wrong_setting "BACKUP_KEEP_DAYS must be a number of days" ;;
    esac
    log "Daily backup at $BACKUP_TIME UTC, kept for $BACKUP_KEEP_DAYS days"

    if [ ! -f "$BACKUP_DIR/.first-start" ]; then
        date +%s > "$BACKUP_DIR/.first-start" || report_failure "The PostgreSQL backup failed: $BACKUP_DIR is not writable"
    fi

    while true; do
        _wait=60
        if is_due; then
            backup_or_report || _wait=$BACKUP_RETRY_SECONDS
        fi
        sleep "$_wait" &
        wait $!
    done
}

admin_sql() {
    psql --no-psqlrc --quiet --tuples-only --no-align --set ON_ERROR_STOP=1 --dbname=postgres "$@"
}

# Restores next to the current database and swaps the names at the end, so a restore that fails changes nothing.
restore() {
    _path="$BACKUP_DIR/$1"
    [ -f "$_path" ] || die "$1 is not in the backup directory"
    open_lock
    flock -n 9 || die "A backup is running, try again when it is finished"

    _clients=$(admin_sql --command "SELECT string_agg(DISTINCT coalesce(nullif(application_name, ''), 'unnamed'), ', ')
        FROM pg_stat_activity WHERE datname = '$PGDATABASE' AND backend_type = 'client backend'")
    [ -z "$_clients" ] || die "The database is in use by: $_clients. Stop the services first"
    [ -z "$(admin_sql --command "SELECT 1 FROM pg_database WHERE datname = '$REPLACED'")" ] \
        || die "$REPLACED from an earlier restore still exists; drop it first: docker exec postgres-backup dropdb $REPLACED"

    log "Restoring $1"
    dropdb --if-exists "$RESTORING"
    createdb "$RESTORING"
    if ! pg_restore --dbname="$RESTORING" --exit-on-error --single-transaction "$_path"; then
        dropdb --if-exists "$RESTORING"
        die "The restore failed, the database was not changed"
    fi

    admin_sql --single-transaction \
        --command "ALTER DATABASE $PGDATABASE RENAME TO $REPLACED" \
        --command "ALTER DATABASE $RESTORING RENAME TO $PGDATABASE"
    log "Restored. The replaced database is kept as $REPLACED; when it is no longer needed: docker exec postgres-backup dropdb $REPLACED"
}

case "${1:-}" in
    run) run ;;
    now) backup_or_report ;;
    check) check ;;
    list) ls -l "$BACKUP_DIR" ;;
    restore)
        [ $# -eq 2 ] || die "usage: restore FILE"
        restore "$2"
        ;;
    *) die "usage: run | now | check | list | restore FILE" ;;
esac
