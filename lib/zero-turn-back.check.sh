#!/usr/bin/env bash
# Offline check: a gce run with no turn is goal-rejected with its reason, and a feedback round with no turn
# gives back its comments and the counter it bumped, once for each set of comments.
#   bash lib/zero-turn-back.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
for f in _feedback_unack _feedback_round_back _feedback_zero_turn_back; do eval "$(sed -n '/^'"$f"'() {/,/^}/p' "$here/../fxa-sandbox-ctl")"; done
eval "$(sed -n '/^_pipeline_stalled_reason() {/,/^}/p' "$here/pipeline.sh")"
eval "$(sed -n '/^pipeline_launch_log() /p' "$here/pipeline.sh")"
_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
PIPE_STATE_DIR="$tmp" FXA_VM_BACKEND=gce
worktree_branch_for() { echo stor-1; }; _telemetry_worktree_for_key() { echo "$tmp/wt"; }; mkdir -p "$tmp/wt"
vm_is_running() { return 0; }; agent_alive() { return 1; }
vm_exec_as_agent() { echo '{"type":"result","num_turns":0,"result":"/goal cant run while hooks are restricted (allowManagedHooksOnly)"}'; }
check "a gce run with no turn is goal-rejected, with the runner's reason" \
  "goal-rejected: /goal cant run while hooks are restricted (allowManagedHooksOnly)" "$(_pipeline_stalled_reason STOR-1 60)"
S="$tmp/STOR-1"
printf 'Launched at: 1\nRun kind: feedback\n' > "$S.launch.log"
echo 47 > "$S.feedback-acted"; echo 47 > "$S.feedback-seen"; echo 47 > "$S.feedback-noted"; echo 1 > "$S.feedback-rounds"; sleep 1; echo 2 > "$S.feedback-admin-rounds"
_feedback_zero_turn_back STOR-1; rc=$?
check "a feedback round with no turn gives back its comment and the admin round it bumped" "0||1|1" \
  "$rc|$(cat "$S.feedback-seen")|$(cat "$S.feedback-admin-rounds")|$(cat "$S.feedback-rounds")"
echo 47 > "$S.feedback-acted"; echo 47 > "$S.feedback-seen"; echo 2 > "$S.feedback-admin-rounds"
check "the same comments again: no second give-back, so a fault that stays cannot loop" "1|47|2" \
  "$(_feedback_zero_turn_back STOR-1; echo $?)|$(cat "$S.feedback-seen")|$(cat "$S.feedback-admin-rounds")"
printf 'Launched at: 2\nRun kind: fix\n' > "$S.launch.log"; echo 48 > "$S.feedback-acted"
check "a fix run gives back nothing" "1" "$(_feedback_zero_turn_back STOR-1; echo $?)"
exit "$fail"
