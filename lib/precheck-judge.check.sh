#!/usr/bin/env bash
# Offline check that an in-flight ticket's judgment line (a red PR, a stall) wakes one pass, then
# one an hour while it stays, not every pass; and that each pass records what woke it.
#   bash lib/precheck-judge.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
command -v jq >/dev/null || { echo "skip: needs jq"; exit 0; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
eval "$(sed -n '/^cmd_precheck() {/,/^}/p' "$(dirname "$0")/../fxa-sandbox-ctl")"
_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
PIPE_LOCK_DIR="$tmp/pass.lock" PIPE_STATE_DIR="$tmp" PIPE_NAME=test
pipeline_lock() { :; }; pipeline_unlock() { :; }; db_ingest() { :; }
cmd_drain() { :; }; cmd_reap() { :; }; cmd_label() { echo "$*" >> "$tmp/labels"; [ ! -e "$tmp/labelfail" ]; }
jira_done_keys() { :; }; jira_inflight_keys() { :; }; jira_queue_keys() { :; }; jira_keys_in_state() { :; }
pipeline_holding_new() { return 1; }; pipeline_focus_key() { :; }; jira_login_ok() { :; }
gh_feedback() { echo '{}'; }
cmd_reconcile() { [ -s "$tmp/line" ] && cat "$tmp/line"; }
q() { cmd_precheck 2>&1 | head -1 | cut -c1-10; }
echo "FXA-9 pr #90 RED ok=3 fail=1 running=5" > "$tmp/line"
check "an in-flight PR goes red: the pass wakes" "reconcile:" "$(q)"
echo "FXA-9 pr #90 RED ok=6 fail=1 running=2" > "$tmp/line"
check "the same red, only ok and running moved: quiet" "quiet: 0 q" "$(q)"
echo "FXA-9 pr #90 RED ok=7 fail=1 running=0" > "$tmp/line"
check "the same red, and the run ended: the pass wakes, so it can rerun a flake" "reconcile:" "$(q)"
echo "FXA-9 pr #90 RED ok=7 fail=1 running=0" > "$tmp/line"
check "the ended red again: quiet" "quiet: 0 q" "$(q)"
echo "FXA-9 pr #90 RED ok=3 fail=1 running=5" > "$tmp/line"; q >/dev/null; q >/dev/null
check "the pass records what woke it, and that the quiet one woke nothing" '{"reconcile":1}|{}' \
  "$(jq -c .woke "$tmp/passes.jsonl" | sed -n 1p)|$(jq -c .woke "$tmp/passes.jsonl" | sed -n 2p)"
echo "FXA-9 pr #90 RED ok=6 fail=2 running=0" > "$tmp/line"
check "another check fails: the pass wakes" "reconcile:" "$(q)"
check "an hour on, the same line wakes one more pass (a retry)" "reconcile:" "$(FXA_PASS_REJUDGE_S=0 q)"
: > "$tmp/line"; q >/dev/null
echo "FXA-9 pr #90 RED ok=6 fail=2 running=0" > "$tmp/line"
check "red, gone, then the same red again: the pass wakes" "reconcile:" "$(q)"
echo "FXA-9 pr #90 ok=12 fail=0 running=3" > "$tmp/line"
check "a line that needs no judgment never wakes it" "quiet: 0 q" "$(q)"
: > "$tmp/line"; q >/dev/null
echo "FXA-8 stalled no-motion 25m" > "$tmp/line"
check "a run stalls: the pass wakes" "reconcile:" "$(q)"
echo "FXA-8 stalled no-motion 30m" > "$tmp/line"
check "the same stall, only its minutes grew: quiet" "quiet: 0 q" "$(q)"
: > "$tmp/line"; q >/dev/null
echo "FXA-14820 error ERROR: check:frozen (origin/main's copy) rejects this change." > "$tmp/line"
check "a run in error wakes the pass, once" "reconcile:|quiet: 0 q" "$(q)|$(q)"
check "a frozen refusal is the pass's to label, not precheck's" "0" "$(cat "$tmp/labels" 2>/dev/null | grep -c .)"
: > "$tmp/line"; q >/dev/null
echo "FXA-7 error ERROR: gh pr create failed: HTTP 502" > "$tmp/line"
out="$(cmd_precheck 2>&1 | head -1)"
check "any other launch error: precheck labels it blocked launch_error with the line, and the pass wakes to report it" \
  "FXA-7 blocked launch_error ERROR: gh pr create failed: HTTP 502|reconcile: FXA-7 labelled blocked launch_error: ERROR: gh pr create failed: HTTP 502" "$(tail -1 "$tmp/labels")|$out"
: > "$tmp/labels"; echo "FXA-6 error ERROR: no ssh on fxa-auto-2 after 300s" > "$tmp/line"; q >/dev/null
check "a boot failure is not labelled: the skill relaunches it once" "0" "$(grep -c . "$tmp/labels")"
: > "$tmp/line"; q >/dev/null; touch "$tmp/labelfail"
echo "FXA-5 error ERROR: nothing to ship" > "$tmp/line"
check "a failed label falls back to the judgment line" "reconcile: FXA-5 error ERROR: nothing to ship" "$(cmd_precheck 2>&1 | head -1)"
rm -f "$tmp/labelfail"
echo "FXA-9 watching 40s (an error log line elsewhere)" > "$tmp/line"
check "a progress line that only mentions an error does not wake it" "quiet: 0 q" "$(q)"
exit "$fail"
