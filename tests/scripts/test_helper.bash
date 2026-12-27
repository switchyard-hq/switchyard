# Shared setup for the script tests. Each test runs in its own empty working
# directory, with a bin/ directory first on PATH where it puts fakes of the
# programs a script calls (docker, psql, curl, sleep). A fake records how it
# was called in calls.log, so a test can check the script's commands without
# a running stack.

repo_root="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"

setup() {
	work_dir="$BATS_TEST_TMPDIR/work"
	fake_bin="$BATS_TEST_TMPDIR/bin"
	calls_log="$BATS_TEST_TMPDIR/calls.log"
	mkdir -p "$work_dir" "$fake_bin"
	: >"$calls_log"
	export PATH="$fake_bin:$PATH" CALLS_LOG="$calls_log"
	cd "$work_dir" || return 1
}

# fake <program> <body>: a fake program whose body is shell, run with "$@"
# set to the arguments it was called with.
fake() {
	{
		printf '#!/usr/bin/env bash\n'
		printf 'printf "%%s\\n" "%s $*" >>"$CALLS_LOG"\n' "$1"
		printf '%s\n' "$2"
	} >"$fake_bin/$1"
	chmod +x "$fake_bin/$1"
}

# run_script <path in the repo> [args...]: runs a repo script under bash,
# which kcov can trace (the scripts are POSIX sh, so bash runs them as is).
run_script() {
	local script=$1
	shift
	run bash "$repo_root/$script" "$@"
}
