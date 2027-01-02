#!/usr/bin/env bats
# scripts/ops/backup.sh: one pg_dump per database, through the postgres
# container, written to a partial file first.

load test_helper

@test "backs up each database to its own timestamped dump" {
	fake docker 'for arg; do case $arg in --dbname=*) echo "dump of ${arg#--dbname=}" ;; esac; done'

	run_script scripts/ops/backup.sh

	[ "$status" -eq 0 ]
	[ "$(cat backups/team_manager-*.dump)" = "dump of team_manager" ]
	[ "$(cat backups/usage_ledger-*.dump)" = "dump of usage_ledger" ]
	[ "$(cat backups/agent_runner-*.dump)" = "dump of agent_runner" ]
	[[ "$output" == *"backed up team_manager to backups/team_manager-"*".dump (21 bytes)"* ]]
	[[ "$output" == *"backed up usage_ledger to backups/usage_ledger-"*".dump (21 bytes)"* ]]
	! ls backups/*.partial
}

@test "dumps as each database's owner, inside the postgres container" {
	fake docker 'true'

	DATABASES=team_manager run_script scripts/ops/backup.sh

	[ "$status" -eq 0 ]
	grep -qx "docker compose -f deploy/compose.yaml exec -T postgres pg_dump --format=custom --username=team_manager --dbname=team_manager" "$CALLS_LOG"
}

@test "uses the Compose file it is given" {
	fake docker 'true'

	DATABASES=usage_ledger COMPOSE_FILE=other/compose.yaml run_script scripts/ops/backup.sh

	[ "$status" -eq 0 ]
	grep -q "^docker compose -f other/compose.yaml exec" "$CALLS_LOG"
}

@test "a failed dump stops the backup and never leaves a finished dump" {
	fake docker 'echo "pg_dump: connection refused" >&2; exit 1'

	run_script scripts/ops/backup.sh

	[ "$status" -ne 0 ]
	! ls backups/*.dump
	[ "$(wc -l <"$CALLS_LOG")" -eq 1 ]
	[[ "$output" != *"backed up"* ]]
}
