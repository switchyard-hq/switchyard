#!/bin/sh
# Gives each service its own database and role, on the server's first start.
# It creates only what is missing, so make up-knowledge-base and make
# up-agent-runner can run it again on an older volume.
# SECRETS_DIR is for the script's tests.
set -e

secrets_dir=${SECRETS_DIR:-/run/secrets}

create_service_database() {
	service_role=$1
	service_password=$(cat "$secrets_dir/${service_role}_db_password")
	psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" \
		-v role="$service_role" -v password="$service_password" <<'SQL'
SELECT format('CREATE ROLE %I LOGIN PASSWORD %L', :'role', :'password')
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = :'role') \gexec
SELECT format('CREATE DATABASE %I OWNER %I', :'role', :'role')
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = :'role') \gexec
REVOKE ALL ON DATABASE :"role" FROM PUBLIC;
SQL
}

create_service_database team_manager
create_service_database usage_ledger
create_service_database knowledge_base
create_service_database agent_runner
