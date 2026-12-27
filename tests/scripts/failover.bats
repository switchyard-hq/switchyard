#!/usr/bin/env bats
# scripts/demo/failover.sh: the same call is answered by Ollama, then by
# Gemini while Ollama is stopped, then by Ollama again; the demo key is
# revoked at the end.

load test_helper

# The fake gateway answers chat calls from whichever provider the fake
# docker left in place: stopping ollama hands the calls to gemini.
setup_stack() {
	mkdir -p deploy/secrets
	printf 'the-admin-token' >deploy/secrets/admin_token
	printf 'ollama' >"$BATS_TEST_TMPDIR/provider"
	export PROVIDER_FILE="$BATS_TEST_TMPDIR/provider"
	fake sleep 'true'
	fake docker 'case "$*" in
	*" stop ollama") printf gemini >"$PROVIDER_FILE" ;;
	*" up -d --wait ollama") printf ollama >"$PROVIDER_FILE" ;;
	esac'
	fake curl 'case "$*" in
	*/admin/v1/teams/team-1/keys*) printf "{\"id\":\"key-1\",\"key\":\"sk-sy-demo\"}" ;;
	*/admin/v1/teams*) printf "{\"id\":\"team-1\",\"slug\":\"failover-demo\"}" ;;
	*/admin/v1/keys/key-1/revoke*) printf "{\"active\":false}" ;;
	*/v1/chat/completions*) printf "HTTP/1.1 200 OK\r\nX-Switchyard-Provider: %s\r\n\r\n" "$(cat "$PROVIDER_FILE")" ;;
	*) exit 22 ;;
	esac'
}

@test "the client is answered every time, by Ollama, then Gemini, then Ollama" {
	setup_stack

	run_script scripts/demo/failover.sh

	[ "$status" -eq 0 ]
	[[ "${lines[0]}" =~ ^"1. Ollama up     : answered by ollama in "[0-9]+s$ ]]
	[[ "${lines[1]}" =~ ^"2. Ollama stopped: answered by gemini in "[0-9]+s$ ]]
	[[ "${lines[2]}" =~ ^"3. Ollama back   : answered by ollama in "[0-9]+s$ ]]
}

@test "calls the gateway with the demo key and the admin API with the admin token" {
	setup_stack

	run_script scripts/demo/failover.sh

	[ "$status" -eq 0 ]
	grep -q "^curl -sS -o /dev/null -D - http://localhost:8080/v1/chat/completions -H Authorization: Bearer sk-sy-demo" "$CALLS_LOG"
	grep -q "^curl -fsS -X POST http://localhost:8080/admin/v1/teams -H Authorization: Bearer the-admin-token" "$CALLS_LOG"
	[[ "$output" != *"the-admin-token"* ]]
	[[ "$output" != *"sk-sy-demo"* ]]
}

@test "revokes the demo key when it is done" {
	setup_stack

	run_script scripts/demo/failover.sh

	[ "$status" -eq 0 ]
	[ "$(tail -n 1 "$CALLS_LOG")" = "curl -fsS -X POST http://localhost:8080/admin/v1/keys/key-1/revoke -H Authorization: Bearer the-admin-token -H Content-Type: application/json" ]
}

@test "stops and restarts Ollama through the local-llm stack" {
	setup_stack

	run_script scripts/demo/failover.sh

	grep -qx "docker compose -f deploy/compose.yaml -f deploy/compose.local-llm.yaml stop ollama" "$CALLS_LOG"
	grep -qx "docker compose -f deploy/compose.yaml -f deploy/compose.local-llm.yaml up -d --wait ollama" "$CALLS_LOG"
}

@test "reports nobody when the gateway names no provider" {
	setup_stack
	fake curl 'case "$*" in
	*/admin/v1/teams/team-1/keys*) printf "{\"id\":\"key-1\",\"key\":\"sk-sy-demo\"}" ;;
	*/admin/v1/teams*) printf "{\"id\":\"team-1\"}" ;;
	*/v1/chat/completions*) printf "HTTP/1.1 502 Bad Gateway\r\n\r\n" ;;
	esac'

	run_script scripts/demo/failover.sh

	[ "$status" -eq 0 ]
	[[ "${lines[0]}" =~ "answered by nobody in" ]]
}

@test "uses the gateway address it is given" {
	setup_stack

	BASE_URL=http://edge.test:9000 run_script scripts/demo/failover.sh

	grep -q "^curl -fsS -X POST http://edge.test:9000/admin/v1/teams " "$CALLS_LOG"
}
