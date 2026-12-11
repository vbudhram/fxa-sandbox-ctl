---
name: merino-verify
description: Verify a merino-py change in the sandbox. Runs the repo's quality tasks (ruff, bandit, mypy, the OpenAPI schema check) and its unit tests, as the repo's CI runs them, then starts Merino from this checkout and calls its API. With --integration it runs the integration tests in Docker. Use it after each merino-py change, before you say the work is done.
---

# Verify a merino-py change

```bash
bash ~/.claude/skills/merino-verify/verify.sh                # quality, unit tests, the server: about 10 min
bash ~/.claude/skills/merino-verify/verify.sh --quick        # quality, and the unit tests only of the projects your change affects
bash ~/.claude/skills/merino-verify/verify.sh --live         # only the server start and the API calls
bash ~/.claude/skills/merino-verify/verify.sh --integration  # only the integration tests, in Docker: about 15 min
```

The steps, each a row of the verdict table:

1. `moon run ':#quality'`: ruff, bandit, mypy and `merino:openapi-check`. After an API change, run
   `moon run merino:openapi-export` first and commit the schema.
2. `moon run :unit-test`. With `--quick`, moon runs only the projects that your changed files affect.
3. The local services (`moon run workspace:services-up`), then Merino from this checkout on `:8000`: `/__heartbeat__` answers 200, `/api/v1/providers` lists the
   providers, `/api/v1/suggest?q=mozilla` answers 200 with a `suggestions` list, and the start has no
   traceback. The log is `/home/agent/.merino.log`.
4. `--integration`: `moon run merino:integration-test`. Run it when your change touches a backend, a
   job, or code that a unit test cannot reach. It stops the local services first, because the tests
   start their own containers on the same ports.

- Exit 0 means every row passed. Report the verdict table, not the whole log.
- For one test while you work: `moon run merino:unit-test -- -k <keyword>`.
- **Docker is rootless here.** It runs as your user, with no sudo, and the sandbox's network rules apply
  to the containers too. The images of the local services are in the runner already. A pull of
  another image fails unless a team admin approved its registry.
- The server check leaves the local services and Merino running, so you can call the API yourself.
  `--integration` stops the services first.
- The 95% coverage gate (`merino:diff-coverage`) and the image builds run only in the repo's CI. Say
  so in your report. Do not say that they passed.
