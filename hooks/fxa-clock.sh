#!/usr/bin/env bash
# PostToolUse hook on a GCE runner: shows the main agent the time used and the time left before Google deletes
# the runner, $1 seconds after boot. One note each 15 minutes, then each 5 in the last 15, so it can plan the end.
limit="${1:-0}"; [ "$limit" -gt 0 ] 2>/dev/null || exit 0
[ -z "$(jq -r '.agent_id // ""' 2>/dev/null)" ] || exit 0
read -r up _ < "${FXA_CLOCK_UPTIME:-/proc/uptime}" 2>/dev/null; up="${up%%.*}"; [ "${up:-0}" -gt 0 ] 2>/dev/null || exit 0
left=$(( limit - up ))
if [ "$left" -le 900 ]; then mark="l$(( left / 300 ))"; else mark="$(( up / 900 ))"; fi
f="${FXA_CLOCK_STATE:-/tmp/.fxa-clock}"
[ "$mark" != 0 ] && [ "$(cat "$f" 2>/dev/null)" != "$mark" ] || exit 0
echo "$mark" > "$f"
jq -nc --arg t "(Host: $(( up / 60 )) of $(( limit / 60 )) minutes used, $(( left / 60 )) left. Google deletes this runner at $(( limit / 60 )) minutes. Do not hurry: use the time the work needs, and plan to end with about 10 minutes left.)" \
  '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $t}}'
