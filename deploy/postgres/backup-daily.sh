#!/bin/sh
# Backs up the service databases once a day, as long as the stack runs, and
# deletes the daily backups beyond the newest 14. It looks every hour, so a
# computer that was off catches up. scripts/ops/restore.sh restores one.
#
# A failed backup ends the script: the container restarts and tries again,
# and the Container restarting alert fires.
# SECRETS_DIR and BACKUP_DIR are for the script's tests.
set -eu
umask 077 # backups hold email addresses and password hashes

secrets_dir=${SECRETS_DIR:-/run/secrets}
backup_dir=${BACKUP_DIR:-/backups}/daily
backups_kept=14
minutes_between_backups=1440
seconds_between_looks=3600

# Connects as the database's owner, who needs no other right.
as_owner() {
	owner=$1
	shift
	PGPASSWORD=$(cat "$secrets_dir/${owner}_db_password") "$@" --host=postgres --username="$owner" --dbname="$owner"
}

back_up() {
	database=$1
	if [ -n "$(find "$backup_dir" -name "$database-*.dump" -mmin "-$minutes_between_backups")" ]; then
		return
	fi
	backup="$backup_dir/$database-$(date -u +%Y%m%dT%H%M%SZ).dump"
	# Written to a partial file first, so a failed dump never looks like a good one.
	as_owner "$database" pg_dump --format=custom --file="$backup.partial"
	# Whoever owns the backups folder on the host can read and restore it.
	chown "$(stat -c %u:%g "$backup_dir/..")" "$backup.partial"
	mv "$backup.partial" "$backup"
	echo "backed up $database to $backup"
	# The time in the name sorts them, oldest first.
	find "$backup_dir" -name "$database-*.dump" | sort | head -n "-$backups_kept" | xargs -r rm --
}

mkdir -p "$backup_dir"
chown "$(stat -c %u:%g "$backup_dir/..")" "$backup_dir"
while true; do
	# An older volume has no agent_runner until make up-agent-runner. The
	# knowledge base is left out: it is rebuilt from its files.
	databases=$(as_owner team_manager psql --no-align --tuples-only --command="SELECT datname FROM pg_database WHERE datname IN ('team_manager', 'usage_ledger', 'agent_runner')")
	for database in $databases; do
		back_up "$database"
	done
	sleep "$seconds_between_looks"
done
