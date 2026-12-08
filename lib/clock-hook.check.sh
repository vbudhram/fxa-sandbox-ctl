#!/usr/bin/env bash
# Offline check for hooks/fxa-clock.sh (the runner's clock note) and for the agent's problem report at finish.
#   bash lib/clock-hook.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"
t="$(mktemp -d "${TMPDIR:-/tmp}/clock.XXXXXX")"; trap 'rm -rf "$t"' EXIT
# hook <uptime seconds> [stdin JSON]   The note's text, with a 5400 s limit.
hook() { echo "$1 0.00" > "$t/up"; echo "${2:-{\}}" | FXA_CLOCK_UPTIME="$t/up" FXA_CLOCK_STATE="$t/state" bash "$here/../hooks/fxa-clock.sh" "${3-5400}" | jq -r '.hookSpecificOutput.additionalContext // ""'; }

check "the first 15 minutes show no note" "" "$(hook 600.5)"
check "minute 15 shows the time used and left" "1" "$(hook 905 | grep -c '15 of 90 minutes used, 74 left')"
check "the same 15 minutes show it once" "" "$(hook 1500)"
check "a subagent's tool call shows no note" "" "$(hook 1900 '{"agent_id":"a1"}')"
check "the next 15 minutes show it again" "1" "$(hook 1900 | grep -c '31 of 90')"
check "the last 15 minutes show a note each 5" "1|0|1" "$(hook 4600 | grep -c '13 left')|$(hook 4700 | grep -c left)|$(hook 4850 | grep -c '9 left')"
check "no limit, no note" "" "$(rm -f "$t/state"; hook 2000 '{}' 0)"

# The settings name the hook only for a runner with a run limit.
eval "$(sed -n '/^_vm_skill_blocklist() {/,/^}/p; /^_vm_settings_json() {/,/^}/p' "$here/agent.sh")"
clock() { jq -r '[.hooks.PostToolUse[].hooks[].command | select(test("fxa-clock"))] | join(",")'; }
check "the settings pass the run limit to the hook" "bash /home/agent/.claude/hooks/fxa-clock.sh 5400" "$(_vm_settings_json "$t/none" 5400 | clock)"
check "no limit: no clock hook" "|" "$(_vm_settings_json "$t/none" 0 | clock)|$(_vm_settings_json "$t/none" | clock)"

# finish: each line of the agent's problem report is one error for the ticket, as plain characters, 5 at most.
eval "$(sed -n '/^_finish_env_gaps() {/,/^}/p' "$here/finish.sh")"
errors_record() { printf '%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5" >> "$t/errors"; }
mkdir -p "$t/wt"; printf 'jira__getJiraIssue returns 401 $(rm -rf /)\n\njira__getJiraIssue returns 401 $(rm -rf /)\nb\nc\nd\ne\nf\n' > "$t/wt/.fxa-problems.txt"
_finish_env_gaps "$t/wt" FXA-1
check "finish: a problem line is one error, with plain characters" "pipeline|agent_problem|FXA-1|agent|the agent reports: jira__getJiraIssue returns 401 rm -rf /" "$(grep jira "$t/errors")"
check "finish: 5 lines at most, no empty line, no repeat" "3" "$(wc -l < "$t/errors" | tr -d ' ')"
rm -f "$t/errors" "$t/wt/.fxa-problems.txt"; _finish_env_gaps "$t/wt" FXA-1
check "finish: no report, no error" no "$([ -e "$t/errors" ] && echo yes || echo no)"
exit "$fail"
