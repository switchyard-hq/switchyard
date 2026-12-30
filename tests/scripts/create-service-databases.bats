#!/usr/bin/env bats
# deploy/postgres/create-service-databases.sh: on PostgreSQL's first start,
# a database and a login role per service, owned by that role.

load test_helper

setup_secrets() {
	export SECRETS_DIR="$BATS_TEST_TMPDIR/secrets" POSTGRES_USER=switchyard POSTGRES_DB=switchyard
	mkdir -p "$SECRETS_DIR"
	printf 'team-manager-password' >"$SECRETS_DIR/team_manager_db_password"
	printf 'usage-ledger-password' >"$SECRETS_DIR/usage_ledger_db_password"
	printf 'knowledge-base-password' >"$SECRETS_DIR/knowledge_base_db_password"
	printf 'agent-runner-password' >"$SECRETS_DIR/agent_runner_db_password"
}

@test "creates a database and a role for each service, with its own password" {
	setup_secrets
	fake psql 'cat >>"$CALLS_LOG.sql"'

	run_script deploy/postgres/create-service-databases.sh

	[ "$status" -eq 0 ]
	grep -qx "psql -v ON_ERROR_STOP=1 --username switchyard --dbname switchyard -v role=team_manager -v password=team-manager-password" "$CALLS_LOG"
	grep -qx "psql -v ON_ERROR_STOP=1 --username switchyard --dbname switchyard -v role=usage_ledger -v password=usage-ledger-password" "$CALLS_LOG"
	grep -qx "psql -v ON_ERROR_STOP=1 --username switchyard --dbname switchyard -v role=knowledge_base -v password=knowledge-base-password" "$CALLS_LOG"
	grep -qx "psql -v ON_ERROR_STOP=1 --username switchyard --dbname switchyard -v role=agent_runner -v password=agent-runner-password" "$CALLS_LOG"
	[ "$(grep -c "CREATE ROLE %I LOGIN PASSWORD %L" "$CALLS_LOG.sql")" -eq 4 ]
	[ "$(grep -c "CREATE DATABASE %I OWNER %I" "$CALLS_LOG.sql")" -eq 4 ]
	[ "$(grep -c '^REVOKE ALL ON DATABASE :"role" FROM PUBLIC;$' "$CALLS_LOG.sql")" -eq 4 ]
	# Only what is missing: the script runs again on older volumes.
	[ "$(grep -c 'WHERE NOT EXISTS .* \\gexec$' "$CALLS_LOG.sql")" -eq 8 ]
}

@test "stops at the first service whose database cannot be created" {
	setup_secrets
	fake psql 'cat >/dev/null; exit 3'

	run_script deploy/postgres/create-service-databases.sh

	[ "$status" -eq 3 ]
	[ "$(wc -l <"$CALLS_LOG")" -eq 1 ]
}

@test "stops when a service's password secret is missing" {
	setup_secrets
	rm "$SECRETS_DIR/team_manager_db_password"
	fake psql 'cat >/dev/null'

	run_script deploy/postgres/create-service-databases.sh

	[ "$status" -ne 0 ]
	[ ! -s "$CALLS_LOG" ]
}
