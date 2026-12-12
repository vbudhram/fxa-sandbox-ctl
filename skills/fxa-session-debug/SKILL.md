---
name: fxa-session-debug
description: Use when a Slack agent session failed, stalled, or said "Something went wrong", or someone pastes the fxa-agent thread and asks what happened. Collects the session's record, boot and finish logs, recorded errors and last messages, and maps the symptom to a known cause and fix.
allowed-tools: Bash, Read, Grep
---

# Why did this session fail?

## 1. Find the session and collect everything

```bash
bash ~/Desktop/working2/fxa-sandbox-ctl/skills/fxa-session-debug/why.sh [agent-xxxx]
```

With no key it takes the newest session. A pasted thread rarely shows the
key. Use `fxa-sandbox-ctl session list` (newest first, with the thread ID) or
`session report <Slack link | thread ID>`. The report shows every session of
the thread and the total cost, then the newest session in full.
The controller runs on the manager VM, so run it there:

```bash
bash ~/Desktop/working2/fxa-sandbox-ctl/skills/fxa-manager/vm.sh run 'bash skills/fxa-session-debug/why.sh agent-xxxx'
```

The script masks known token formats. Never print a `.env` or a token.

## 2. Match the symptom

| In the thread or the log | Cause | What to do |
|---|---|---|
| `runner is at '', slot is at '<sha>'` or `could not reach the runner to pin it` | The IAP ssh failed at the pin step | Retried now; if it keeps failing, IAP is degraded. Try again later |
| `egress firewall did not apply` | The IAP ssh failed at the firewall step | Same as above |
| `Connection timed out during banner exchange` | An IAP tunnel blip before login | `_gce_ssh` tries 3 times, with a wait of 3 s, then 6 s |
| `gcloud.compute.instances.create ... Internal error` | GCP's own fault | `vm_clone` now tries the next zone |
| `stocked out` in every zone | No capacity for `c4a-standard-4` or the fallback `t2a-standard-4` | Wait, or set `FXA_GCE_ZONES` |
| `I paused: this session reached its usage limit` | The bot's cost cap (`SESSION_COST_CAP`, default $15) | A reply resumes with a new limit; raise the cap in the bot's `.env` |
| `Paused: my question above still waits for your answer` | 10 min with no activity (`FXA_SESSION_IDLE_SECONDS`, default 600) while the agent's question waits; a pause with no question posts nothing | A reply resumes; an open desktop counts as activity |
| `handoff file not found` | The agent wrote no handoff, so nothing was pushed; its reason is in the reply above it | Read the reply; steer and try again |
| `timed out after` … `waiting for handoff file` | ssh dropped after the wrap-up, or the agent is still writing | The work is still there; try Open PR again |
| `Agent sessions are paused right now (<reason>)` | The operator's kill switch | `fxa-sandbox-ctl sessions resume` when the reason is dealt with |
| `nothing to push: no files changed` | The session changed no files | Nothing to ship |
| `no run token for the LLM proxy` | The controller has no `FXA_LLM_PROXY_URL`, or the proxy token could not be made | Check `FXA_LLM_PROXY_URL` in the controller's `.env` and `systemctl is-active fxa-llm-proxy` |
| `Setup failed` after `Done` in older threads | Only the status wording (fixed) | Look at the error line below it |
| a crash entry `ctl/crash` in the errors | An unexpected failure inside the controller | `fxa-sandbox-ctl errors show <sig>`; fix, then `errors resolve` |
| a review round `blocked` by the runner, not the change, and the runner is fixed now | The round pushed no fix; the `blocked` label unmarked the comments it acted on | `fxa-sandbox-ctl --pipeline <team> label <KEY> done`: the next pass starts the round again (within 5 min) |
| `Open PR failed: ERROR: could not create the tree as the App.` after `rebuilt this change on top of it`, and `curl: (22) ... 422` in `<key>.finish.log` | The bot pushed its change, then a person pushed on top; the rebuild was empty and GitHub refuses an empty tree (fixed in c51f043) | After the deploy, tap *Open PR* again: the branch already holds the whole change |
| `pipeline/runner_tool` in the errors: "a runner tool is not built for the runner's CPU" | An x86-64 tool on an arm64 runner (or the reverse); the agent worked around it | Fix the download in the profile's `boot.sh` or `03b-toolchain.sh` to take `uname -m`'s build |
| `I did not switch to <PR>: only a team admin can move this session` | The agent wrote `host: target`, and no team admin's own message of that turn named the exact PR or branch (`<key>.admin-words.jsonl`) | Ask a team admin to say it in the thread: "work on <PR link>" |
| `I did not switch to <PR>: <branch> is a default or release branch`, `protected`, or `the base of an open PR` | The host never writes those branches | Ask for a PR, or "open a separate PR" |
| `Open PR failed: <branch> has another writer (thread:... or ticket:...)` | Another thread or ticket holds the branch's lock (`branch-locks/` under the sessions folder) | A team admin moves it here: "work on <its PR link>" |
| The agent works in the wrong tree after a switch | The record's `targets`, `current` and `target_path` name the current target's worktree (`/home/agent/targets/<branch>`), and `target_log` names who switched | Check the host note in the queue; a resume boots the current target at `/workspace` |
| `runner/profile_boot` in the errors: `profile boot failed: cargo build failed (see /var/log/<file>.log)` | A team profile's boot step failed on the runner; the named log went with the runner | Read the `.postmortem` file the error's log names (`<key>.postmortem` beside the session): its `build:` lines hold the step's error |

## 3. Report

Say, in plain words: what the person saw, what actually failed (quote one log
line), whether their work is safe, and what they can do now (usually "tag me
again" or "reply here"). If it is a new cause, fix it with `/fxa-ctl-dev`,
add a row to this table, and resolve the error signature.
