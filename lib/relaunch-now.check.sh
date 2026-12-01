#!/usr/bin/env bash
# Offline check of `relaunch-now KEY`: a launch records its round, and the dashboard's relaunch of a failed run repeats
# it on the same slot, with the same context, CI file and tooling rules; a run that did not fail is refused.
#   bash lib/relaunch-now.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(dirname "$0")"
for f in _relaunch_save cmd_relaunch_now; do eval "$(sed -n '/^'"$f"'() {/,/^}/p' "$here/../fxa-sandbox-ctl")"; done
PIPE_STATE_DIR="$tmp/state"; mkdir -p "$PIPE_STATE_DIR" "$tmp/tmp/feedback"
_key() { echo "$1"; }; pipeline_label_for() { echo "ai-fixme-$1"; }
jira_has_label() { case "$2" in *inflight) [ -n "${INFLIGHT:-}" ] ;; *blocked) [ -n "${BLOCKED:-}" ] ;; esac; }
pipeline_progress() { echo "$1 ${STAGE:-watching} detail"; }
pipeline_lock() { echo lock >> "$tmp/log"; echo acquired; }
pipeline_unlock() { echo unlock >> "$tmp/log"; }
cmd_label() { echo "label $*" >> "$tmp/log"; }
cmd_launch() { echo "launch $* tooling=${FXA_ALLOW_TOOLING_EDITS:-} ci_edits=${FXA_ALLOW_CI_EDITS:-}" >> "$tmp/log"; [ -z "${BAD:-}" ] || { echo "ERROR: no ssh on fxa-auto-1"; return 1; }; }
jira_comment() { echo "comment $1" >> "$tmp/log"; }
log() { touch "$tmp/log"; paste -sd'|' "$tmp/log"; rm -f "$tmp/log"; }
S="$PIPE_STATE_DIR"

echo "the comments" > "$tmp/tmp/feedback/fxa-FXA-1-context.md"; echo "ci cause" > "$tmp/ci.md"
FXA_ALLOW_CI_EDITS=1 _relaunch_save FXA-1 fxa-auto-2 "$tmp/tmp/feedback/fxa-FXA-1-context.md" "$tmp/ci.md" ""
rm -rf "$tmp/tmp"
check "a launch records its round, and copies its files, keeping a feedback context under feedback/" \
  '{"slot":"fxa-auto-2","ctx":"'"$S"'/relaunch/feedback/fxa-FXA-1-context.md","ci":true,"rebase":false,"tooling":false,"ci_edits":true}|the comments|ci cause' \
  "$(cat "$S/FXA-1.relaunch.json")|$(cat "$S/relaunch/feedback/fxa-FXA-1-context.md")|$(cat "$S/relaunch/fxa-FXA-1-ci.md")"

out="$(INFLIGHT=1 STAGE=stalled FXA_TEAM_ACTOR=admin@example.com cmd_relaunch_now FXA-1 2>&1)"; rc=$?
check "a stalled run: the same round on the same slot, its files, its CI rule; unlocked; a comment" \
  "0|FXA-1 relaunched on fxa-auto-2|lock|launch FXA-1 fxa-auto-2 $S/relaunch/feedback/fxa-FXA-1-context.md --ci $S/relaunch/fxa-FXA-1-ci.md tooling= ci_edits=1|unlock|comment FXA-1" \
  "$rc|$out|$(log)"
INFLIGHT=1 STAGE=watching cmd_relaunch_now FXA-1 >/dev/null 2>&1; rc=$?
check "a run that still works: 2, nothing done" "2|" "$rc|$(log)"
printf '1\tattempts\tused 2 of 2\n' > "$S/FXA-1.blocked-why"
BLOCKED=1 cmd_relaunch_now FXA-1 >/dev/null 2>&1; rc=$?
check "blocked at its attempt cap: 2, nothing done (Launch the agent covers it)" "2|" "$rc|$(log)"
printf '1\tdead_vm\tthe VM died twice\n' > "$S/FXA-1.blocked-why"
out="$(BLOCKED=1 BAD=1 cmd_relaunch_now FXA-1 2>&1)"; rc=$?
check "blocked dead_vm, and the relaunch fails: labelled inflight first, then blocked again with the reason" \
  "1|lock|label FXA-1 inflight|launch FXA-1 fxa-auto-2 $S/relaunch/feedback/fxa-FXA-1-context.md --ci $S/relaunch/fxa-FXA-1-ci.md tooling= ci_edits=1|unlock|label FXA-1 blocked dead_vm ERROR: no ssh on fxa-auto-1" \
  "$rc|$(log)"
_relaunch_save FXA-2 fxa-auto-3 "" "" 1
out="$(INFLIGHT=1 STAGE=error FXA_ALLOW_TOOLING_EDITS=1 cmd_relaunch_now FXA-2 2>&1)"; rc=$?
check "a rebase round with no context: --rebase, and the caller's tooling override does not carry over" \
  "0|lock|launch FXA-2 fxa-auto-3 --rebase tooling= ci_edits=|unlock|comment FXA-2" "$rc|$(log)"
check "a ticket with no launch record: 2" "2" "$(INFLIGHT=1 STAGE=stalled cmd_relaunch_now FXA-3 >/dev/null 2>&1; echo $?)"
exit "$fail"
