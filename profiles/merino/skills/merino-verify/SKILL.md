---
name: merino-verify
description: Verify a merino-py change in the sandbox. Runs the tasks of the repo's CI (ruff, bandit, mypy, the OpenAPI schema check, the unit and integration tests, the 95% coverage gate), only for the projects the change affects, then starts Merino from this checkout and calls its API. Use it after each merino-py change, before you say the work is done.
---

# Verify a merino-py change

```bash
bash ~/.claude/skills/merino-verify/verify.sh                # the CI tasks for the affected projects, then the server
bash ~/.claude/skills/merino-verify/verify.sh --quick        # only the quality tasks and the unit tests of the affected projects
bash ~/.claude/skills/merino-verify/verify.sh --live         # only the server start and the API calls
bash ~/.claude/skills/merino-verify/verify.sh --integration  # all the integration tests, affected or not: about 15 min
```

"Affected" is what moon finds from the files your branch and your working tree change against
`origin/main`. A change to one project runs only that project's tasks, so a small change takes a few
minutes. The steps, each task a row of the verdict table:

1. `':#quality' load-tests:validate`: ruff, bandit, mypy and `merino:openapi-check`. After an API
   change, run `moon run merino:openapi-export` first and keep the schema.
2. `:test merino:diff-coverage`: the unit tests, the integration tests in Docker, and the 95% gate on
   the changed lines. A fail of the gate means the change needs tests. This step stops the local
   services first, because the tests start their own containers on the same ports. A change to
   Merino itself takes about 10 min here.
3. The local services (`moon run workspace:services-up`), then Merino from this checkout on `:8000`:
   `/__heartbeat__` answers 200, `/api/v1/providers` lists the providers, `/api/v1/suggest?q=mozilla`
   answers 200 with a `suggestions` list, and the start has no traceback. The log is
   `/home/agent/.merino.log`.

- Exit 0 means every row passed. Report the verdict table, not the whole log.
- The tasks run with `RUSTFLAGS="-D warnings"`, as CI does: a Rust warning fails here too.
- A `CI` row names a check that only the repo's CI runs (the docs build, the image builds). Say so in
  your report. Do not say that those passed.
- The run writes `.fxa-verify-verdict.txt` in the checkout. The host reads it for the PR. Do not edit it.
- For one test while you work: `moon run merino:unit-test -- -k <keyword>`.
- **Docker is rootless here.** It runs as your user, with no sudo, and the sandbox's network rules apply
  to the containers too. The images of the local services are in the runner already. A pull of
  another image fails unless a team admin approved its registry.
- The server check leaves the local services and Merino running, so you can call the API yourself.
