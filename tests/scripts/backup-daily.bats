#!/usr/bin/env bats
# deploy/postgres/backup-daily.sh: a backup a day per database, the newest 14
# kept. The fake sleep ends the script after its first look.

load test_helper

setup_server() {
	export SECRETS_DIR="$BATS_TEST_TMPDIR/secrets" BACKUP_DIR="$BATS_TEST_TMPDIR/backups"
	mkdir -p "$SECRETS_DIR" "$BACKUP_DIR/daily"
	for database in team_manager usage_ledger agent_runner; do
		printf '%s-password' "$database" >"$SECRETS_DIR/${database}_db_password"
	done
	fake sleep 'exit 9'
	fake psql 'printf "team_manager\nusage_ledger\nagent_runner\n"'
	fake pg_dump 'for arg; do case $arg in --file=*) echo "$PGPASSWORD" >"${arg#--file=}" ;; esac; done'
}

@test "backs up every database as its owner, then waits an hour" {
	setup_server

	run_script deploy/postgres/backup-daily.sh

	[ "$status" -eq 9 ]
	for database in team_manager usage_ledger agent_runner; do
		[ "$(cat "$BACKUP_DIR/daily/$database-"*.dump)" = "$database-password" ]
		grep -q "^pg_dump --format=custom --file=.* --host=postgres --username=$database --dbname=$database$" "$CALLS_LOG"
	done
	grep -qx "sleep 3600" "$CALLS_LOG"
	! ls "$BACKUP_DIR"/daily/*.partial
}

@test "only the owner can read a backup" {
	setup_server

	run_script deploy/postgres/backup-daily.sh

	[ "$(stat -c %a "$BACKUP_DIR/daily/team_manager-"*.dump)" = 600 ]
}

@test "skips a database that was backed up within the day, and not one that was not" {
	setup_server
	touch "$BACKUP_DIR/daily/team_manager-20270101T000000Z.dump"
	touch -d "25 hours ago" "$BACKUP_DIR/daily/usage_ledger-20270101T000000Z.dump"

	run_script deploy/postgres/backup-daily.sh

	[ "$(ls "$BACKUP_DIR"/daily/team_manager-* | wc -l)" -eq 1 ]
	[ "$(ls "$BACKUP_DIR"/daily/usage_ledger-* | wc -l)" -eq 2 ]
}

@test "keeps the newest 14 of each database and no backup made by hand is touched" {
	setup_server
	for day in $(seq 10 29); do
		touch -d "2 days ago" "$BACKUP_DIR/daily/team_manager-202612${day}T000000Z.dump"
	done
	touch -d "2 years ago" "$BACKUP_DIR/team_manager-20250101T000000Z.dump"

	run_script deploy/postgres/backup-daily.sh

	[ "$(ls "$BACKUP_DIR"/daily/team_manager-* | wc -l)" -eq 14 ]
	[ ! -e "$BACKUP_DIR/daily/team_manager-20261216T000000Z.dump" ]
	[ -e "$BACKUP_DIR/daily/team_manager-20261217T000000Z.dump" ]
	[ -e "$BACKUP_DIR/team_manager-20250101T000000Z.dump" ]
}

@test "a failed dump ends the script, leaves no finished backup and deletes no older one" {
	setup_server
	touch -d "2 days ago" "$BACKUP_DIR/daily/team_manager-20261231T000000Z.dump"
	fake pg_dump 'echo "pg_dump: connection refused" >&2; exit 1'

	run_script deploy/postgres/backup-daily.sh

	[ "$status" -eq 1 ]
	[ "$(ls "$BACKUP_DIR"/daily/*.dump)" = "$BACKUP_DIR/daily/team_manager-20261231T000000Z.dump" ]
	! grep -q "^sleep" "$CALLS_LOG"
}
