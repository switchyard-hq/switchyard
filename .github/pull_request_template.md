## Summary

<!-- What does this change and why? -->

## Test evidence

<!-- Commands you ran and what they showed. -->

## Checklist

<!-- Lint, coverage and security scans are enforced by CI; these are the things a reviewer checks by hand. -->

- [ ] One topic; branch `JIRA-023/what-we-do` and title `[JIRA-023] What we do`, or `chore/` with `[Chore]` and `bug/` with `[Bug]` when there is no ticket
- [ ] `make all` passes locally
- [ ] Unit tests cover the change; an e2e test covers any behaviour a user can see
- [ ] New behaviour has logs (once, at the edge), metrics and, if it can page, an alert with a runbook entry
- [ ] Errors are wrapped and handled once
- [ ] No secrets, API keys or prompt text are logged
- [ ] OpenAPI spec and README updated where behaviour, endpoints or operations changed
