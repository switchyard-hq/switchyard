# Runs the shell scripts' unit tests (bats) under kcov, which records which
# lines ran and writes a coverage report SonarQube reads. make test-scripts
# builds and runs it; it copies nothing in, the repo is mounted.
FROM ubuntu:26.04

RUN apt-get update \
	&& apt-get install -y --no-install-recommends bats kcov \
	&& rm -rf /var/lib/apt/lists/*
