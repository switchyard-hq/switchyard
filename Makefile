# Switchyard developer commands: run the services together, and check
# and test the stack. Each service builds and tests itself in its own repo.
# `make help` lists the targets. Needs a POSIX shell: on Windows, Git Bash
# or WSL.

SHELL := sh

# ---- Settings: override on the command line ---------------------------------

# The GitHub organisation the service repos live in, cloned by make repos.
ORG ?= switchyard-hq
# The service repos, cloned beside this one (deploy/compose.yaml builds them).
SERVICE_REPOS = llm-gateway team-manager usage-ledger admin-console knowledge-base agent-runner
OLLAMA_MODEL ?= gemma3:270m
# The edge image's name, and the most it may weigh to download, in MB.
IMAGE        ?= switchyard-edge
IMAGE_MAX_MB ?= 12
# promtool comes in the Prometheus image; keep in step with deploy/compose.yaml.
PROMETHEUS_IMAGE ?= prom/prometheus:v3.17.0
# Where the acceptance tests point: tests/acceptance/config/configuration-$(ENV).yaml.
ENV            ?= local
TAVERN_VERSION ?= 4.0.2
# Checks the CloudFormation template in deploy/aws.
CFN_LINT_VERSION ?= 1.64.0
# What test-acceptance runs: everything that needs nothing but the stack itself.
ACCEPTANCE_TESTS ?= --ignore=knowledge-base --ignore=sign-in --ignore=agent-runner
# The shell scripts' unit tests (bats) run under kcov in this image (tests/scripts/Dockerfile).
SCRIPT_TEST_IMAGE ?= switchyard-script-tests

COMPOSE = docker compose -f deploy/compose.yaml
OVERRIDES = compose.local-llm.yaml compose.mock-llm.yaml compose.tls.yaml compose.knowledge-base.yaml compose.agent-runner.yaml

.PHONY: help all repos check-deploy check-aws check-observability test-scripts docker \
	up up-mock-llm up-local-llm up-tls up-knowledge-base up-agent-runner upload-knowledge check-knowledge certs down secrets test-acceptance test-acceptance-knowledge-base \
	test-acceptance-agent-runner test-acceptance-sign-in

# ---- Everyday ---------------------------------------------------------------

help: ## List the targets.
	@grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | sed 's/:.*## /\t/'

all: check-deploy check-aws check-observability test-scripts ## Every check a PR needs that runs without a stack.

repos: ## Clone the service repos beside this one, where the stack builds them from; pull those already there.
	@for repo in $(SERVICE_REPOS); do \
		if [ -d "../$$repo/.git" ]; then git -C "../$$repo" pull --ff-only --quiet && echo "pulled ../$$repo"; \
		else git clone --quiet "https://github.com/$(ORG)/$$repo.git" "../$$repo" && echo "cloned ../$$repo"; fi; \
	done

# ---- Checks -----------------------------------------------------------------

check-deploy: secrets ## Check the Compose file with every override.
	$(COMPOSE) config --quiet
	@for override in $(OVERRIDES); do \
		$(COMPOSE) -f "deploy/$$override" config --quiet && echo "deploy/$$override: ok" || exit 1; \
	done

check-aws: ## Check the knowledge base's AWS template (cfn-lint, in Docker).
	MSYS_NO_PATHCONV=1 docker run --rm -v "$(CURDIR)/deploy/aws:/aws:ro" python:3.13-slim sh -c \
		'pip install -q --root-user-action=ignore cfn-lint==$(CFN_LINT_VERSION) && cfn-lint /aws/knowledge-base.yaml && echo "deploy/aws/knowledge-base.yaml: ok"'

test-scripts: ## Unit-test the shell scripts (bats, in Docker), with line coverage for SonarQube in coverage/scripts (kcov).
	# SQL inside a script is not shell: the tests check its text, and kcov must not count it.
	docker build --quiet --tag $(SCRIPT_TEST_IMAGE) tests/scripts >/dev/null
	rm -rf coverage/scripts && mkdir -p coverage/scripts
	MSYS_NO_PATHCONV=1 docker run --rm --user "$$(id -u):$$(id -g)" -e HOME=/tmp -v "$(CURDIR):/repo" -w /repo $(SCRIPT_TEST_IMAGE) \
		kcov --include-path=/repo/scripts,/repo/deploy/postgres --exclude-line='SELECT format(,WHERE NOT EXISTS,REVOKE ALL' \
		/repo/coverage/scripts bats tests/scripts
	# SonarQube matches report paths to files from the repo root.
	sed 's|path="/repo/|path="|' coverage/scripts/bats.*/sonarqube.xml > coverage/scripts/sonarqube.xml

check-observability: ## Check the Prometheus config and unit-test the recording rules (promtool, in Docker).
	# promtool wants the Qdrant key's file to be there; an empty one will do.
	MSYS_NO_PATHCONV=1 docker run --rm --entrypoint promtool -v "$(CURDIR)/deploy/prometheus:/etc/prometheus:ro" \
		-v /dev/null:/run/secrets/qdrant_api_key:ro $(PROMETHEUS_IMAGE) check config /etc/prometheus/prometheus.yml
	MSYS_NO_PATHCONV=1 docker run --rm --entrypoint promtool -v "$(CURDIR)/deploy/prometheus:/etc/prometheus:ro" \
		-w /etc/prometheus/tests $(PROMETHEUS_IMAGE) test rules slo_test.yml knowledge_test.yml agents_test.yml

docker: ## Build the edge image; fail if it is over IMAGE_MAX_MB.
	docker build -t $(IMAGE) -f deploy/docker/edge.Dockerfile .
	@size=$$(docker save $(IMAGE) | gzip -c | wc -c); \
	echo "image $(IMAGE): $$((size / 1000000)) MB to download (budget $(IMAGE_MAX_MB) MB)"; \
	test $$size -le $$(($(IMAGE_MAX_MB) * 1000000))

# ---- Run the stack ----------------------------------------------------------

up: secrets ## Start the local stack on :8080 and Grafana on :3000; the Gemini key comes from .env.
	$(COMPOSE) up -d --build --wait

up-mock-llm: secrets ## The local stack with a mock in place of Gemini: no key needed.
	$(COMPOSE) -f deploy/compose.mock-llm.yaml up -d --build --wait

up-local-llm: secrets ## The local stack with Ollama first in the chain and Gemini behind it; pulls the model once.
	$(COMPOSE) -f deploy/compose.local-llm.yaml up -d --build --wait
	$(COMPOSE) -f deploy/compose.local-llm.yaml exec ollama ollama pull $(OLLAMA_MODEL)

up-tls: secrets certs ## The local stack with TLS at the edge on https://localhost:8443.
	$(COMPOSE) -f deploy/compose.tls.yaml up -d --build --wait

up-knowledge-base: secrets ## Add the knowledge base, with Qdrant and an S3 and SQS emulator, to the running stack.
	$(COMPOSE) up -d --wait postgres
	MSYS_NO_PATHCONV=1 $(COMPOSE) exec -T postgres sh /docker-entrypoint-initdb.d/create-service-databases.sh
	$(COMPOSE) -f deploy/compose.knowledge-base.yaml up -d --build --wait knowledge-base-api knowledge-base-worker

up-agent-runner: up-knowledge-base ## Add the agent runner to the running stack, with the knowledge base it searches.
	$(COMPOSE) -f deploy/compose.agent-runner.yaml up -d --build --wait agent-runner-api agent-runner-worker ticket-inbox

upload-knowledge: ## Put a file in the knowledge base: FILE=handbook.md TO=shared, or TO=teams/<team-slug>.
	@test -n "$(FILE)" && test -n "$(TO)" || { echo "usage: make upload-knowledge FILE=handbook.md TO=shared"; exit 2; }
	@MSYS_NO_PATHCONV=1 $(COMPOSE) -f deploy/compose.knowledge-base.yaml exec -T aws-emulator python -c \
		'import sys, boto3; boto3.client("s3").put_object(Bucket="switchyard-knowledge", Key=sys.argv[1], Body=sys.stdin.buffer.read())' \
		"knowledge/$(TO)/$(notdir $(FILE))" < "$(FILE)"
	@echo "uploaded knowledge/$(TO)/$(notdir $(FILE))"

check-knowledge: ## Have every file in the knowledge base processed again, and take out those no longer in the bucket.
	@MSYS_NO_PATHCONV=1 $(COMPOSE) -f deploy/compose.knowledge-base.yaml exec -T aws-emulator python -c \
		'import boto3; sqs = boto3.client("sqs"); sqs.purge_queue(QueueUrl=sqs.get_queue_url(QueueName="knowledge-files-failed")["QueueUrl"])'
	@MSYS_NO_PATHCONV=1 $(COMPOSE) -f deploy/compose.knowledge-base.yaml exec -T knowledge-base-worker python -m knowledge_base check-all

certs: ## Write a local TLS certificate for the edge to deploy/certs/ (git-ignored): mkcert if installed, else self-signed.
	@mkdir -p deploy/certs
	@test -s deploy/certs/edge.pem || \
		if command -v mkcert >/dev/null; then \
			mkcert -cert-file deploy/certs/edge.pem -key-file deploy/certs/edge-key.pem localhost 127.0.0.1; \
		else \
			MSYS_NO_PATHCONV=1 openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 365 \
				-subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1 \
				-keyout deploy/certs/edge-key.pem -out deploy/certs/edge.pem 2>/dev/null && \
			echo "self-signed: curl --cacert deploy/certs/edge.pem (mkcert makes one your browser trusts)"; \
		fi
	@chmod 644 deploy/certs/edge-key.pem

down: ## Stop the local stack, with any override's services (data volumes are kept; add -v to docker compose to drop them).
	$(COMPOSE) down --remove-orphans

secrets: ## Create the local stack's secrets in deploy/secrets/ (git-ignored) if they are missing.
	@mkdir -p deploy/secrets backups # Docker would create backups/ as root's
	@test -s deploy/secrets/postgres_password || \
		(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/postgres_password)
	@# Each service's own database role (postgres/create-service-databases.sh) and its URL.
	@for service in team_manager usage_ledger knowledge_base agent_runner; do \
		test -s deploy/secrets/$${service}_db_password || \
			(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/$${service}_db_password); \
		test -s deploy/secrets/$${service}_database_url || \
			printf 'postgres://%s:%s@postgres:5432/%s?sslmode=disable' "$$service" \
			"$$(cat deploy/secrets/$${service}_db_password)" "$$service" > deploy/secrets/$${service}_database_url; \
	done
	@test -s deploy/secrets/admin_token || \
		(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/admin_token)
	@# What the gateways send the internal APIs of team-manager and usage-ledger.
	@test -s deploy/secrets/service_token || \
		(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/service_token)
	@test -s deploy/secrets/qdrant_api_key || \
		(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/qdrant_api_key)
	@test -s deploy/secrets/valkey_password || \
		(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/valkey_password)
	@test -s deploy/secrets/valkey_exporter_password || \
		(head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/valkey_exporter_password)
	@printf '{"redis://exporter@valkey:6379":"%s"}' "$$(cat deploy/secrets/valkey_exporter_password)" \
		> deploy/secrets/valkey_exporter.json
	@# The ACL holds password hashes only; it is rebuilt each time from the password files.
	@printf 'user default off\nuser switchyard on #%s ~ratelimit:* ~spend:* -@all +@read +@write +@scripting +@connection\nuser exporter on #%s -@all +hello +auth +ping +client|setname +info +slowlog|get +slowlog|len +latency|latest +latency|histogram +dbsize +select\n' \
		"$$(tr -d '\n' < deploy/secrets/valkey_password | sha256sum | cut -d' ' -f1)" \
		"$$(tr -d '\n' < deploy/secrets/valkey_exporter_password | sha256sum | cut -d' ' -f1)" \
		> deploy/secrets/valkey_users.acl
	@test -s deploy/secrets/grafana_admin_password || \
		(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > deploy/secrets/grafana_admin_password)

# ---- Tests against the running stack ----------------------------------------

test-acceptance: ## YAML acceptance tests (pytest + Tavern, in Docker) against the running stack: ENV=local (the token comes from deploy/secrets).
	MSYS_NO_PATHCONV=1 docker run --rm --add-host=host.docker.internal:host-gateway \
		-e SWITCHYARD_ADMIN_TOKEN="$${SWITCHYARD_ADMIN_TOKEN:-$$(cat deploy/secrets/admin_token 2>/dev/null)}" \
		-e ACCEPTANCE_RUN_ID=$$(date +%s) \
		-v "$(CURDIR)/tests/acceptance:/acceptance:ro" -w /acceptance python:3.13-slim sh -c \
		'pip install -q --root-user-action=ignore tavern==$(TAVERN_VERSION) && \
		pytest -p no:cacheprovider -v $(ACCEPTANCE_TESTS) --tavern-global-cfg config/configuration-$(ENV).yaml'

test-acceptance-knowledge-base: ## Upload a file and ask about it, against the stack with make up-knowledge-base.
	$(MAKE) upload-knowledge FILE=tests/acceptance/knowledge-base/files/acceptance-leave-policy.md TO=shared
	$(MAKE) test-acceptance ACCEPTANCE_TESTS=knowledge-base

test-acceptance-agent-runner: ## Upload a file and have agents draft a ticket from it, against the stack with make up-agent-runner.
	$(MAKE) upload-knowledge FILE=tests/acceptance/knowledge-base/files/acceptance-leave-policy.md TO=shared
	$(MAKE) test-acceptance ACCEPTANCE_TESTS=agent-runner

test-acceptance-sign-in: ## Sign a person up and in and use every admin API, against a stack with make up-knowledge-base.
	$(MAKE) test-acceptance ACCEPTANCE_TESTS=sign-in
