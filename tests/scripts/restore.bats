#!/usr/bin/env bats
# scripts/ops/restore.sh: restores a dump into the database it is named
# after, in one transaction, and refuses anything else.

load test_helper

@test "restores a dump into the database it is named after" {
	mkdir backups && printf 'dump bytes' >backups/usage_ledger-20261227T090000Z.dump
	fake docker 'cat >"$CALLS_LOG.stdin"'

	run_script scripts/ops/restore.sh backups/usage_ledger-20261227T090000Z.dump

	[ "$status" -eq 0 ]
	[ "$output" = "restored backups/usage_ledger-20261227T090000Z.dump into usage_ledger" ]
	grep -qx "docker compose -f deploy/compose.yaml exec -T postgres pg_restore --clean --if-exists --single-transaction --exit-on-error --username=usage_ledger --dbname=usage_ledger" "$CALLS_LOG"
	[ "$(cat "$CALLS_LOG.stdin")" = "dump bytes" ]
}

@test "uses the Compose file it is given" {
	printf 'x' >team_manager-20261227T090000Z.dump
	fake docker 'cat >/dev/null'

	COMPOSE_FILE=other/compose.yaml run_script scripts/ops/restore.sh team_manager-20261227T090000Z.dump

	[ "$status" -eq 0 ]
	grep -q "^docker compose -f other/compose.yaml exec -T postgres pg_restore .*--dbname=team_manager$" "$CALLS_LOG"
}

@test "refuses to run without exactly one backup file" {
	fake docker 'true'

	run_script scripts/ops/restore.sh
	[ "$status" -eq 2 ]
	[[ "$output" == "usage: "*"restore.sh <backup file>" ]]

	run_script scripts/ops/restore.sh a.dump b.dump
	[ "$status" -eq 2 ]
	[ ! -s "$CALLS_LOG" ]
}

@test "refuses a missing or empty file" {
	fake docker 'true'
	: >team_manager-20261227T090000Z.dump

	run_script scripts/ops/restore.sh team_manager-20261227T090000Z.dump
	[ "$status" -eq 2 ]

	run_script scripts/ops/restore.sh no-such-file.dump
	[ "$status" -eq 2 ]
	[ ! -s "$CALLS_LOG" ]
}

@test "refuses a file not named after a service database" {
	printf 'x' >switchyard-20261227T090000Z.dump
	fake docker 'true'

	run_script scripts/ops/restore.sh switchyard-20261227T090000Z.dump

	[ "$status" -eq 2 ]
	[[ "$output" == *"switchyard-20261227T090000Z.dump is not named <team_manager|usage_ledger|agent_runner>-<time>.dump" ]]
	[ ! -s "$CALLS_LOG" ]
}

@test "a failed restore does not report success" {
	printf 'x' >team_manager-20261227T090000Z.dump
	fake docker 'cat >/dev/null; echo "pg_restore: error" >&2; exit 1'

	run_script scripts/ops/restore.sh team_manager-20261227T090000Z.dump

	[ "$status" -ne 0 ]
	[[ "$output" != *"restored"* ]]
}
