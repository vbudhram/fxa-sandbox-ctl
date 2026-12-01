#!/usr/bin/env bash
# Offline check of `launch-now KEY`: the dashboard's admin launch labels inflight under the pass lock, launches with every
# tooling edit allowed, and gives a failed launch back as blocked launch_error.
#   bash lib/launch-now.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(dirname "$0")"
eval "$(sed -n '/^cmd_launch_now() {/,/^}/p' "$here/../fxa-sandbox-ctl")"
_key() { echo "$1"; }; pipeline_label_for() { echo "ai-fixme-$1"; }
jira_has_label() { [ "$1" = FXA-9 ]; }
pipeline_lock() { [ -z "${LOCKED:-}" ] || { echo "locked: another pass started 5s ago"; return 1; }; echo lock >> "$tmp/log"; echo acquired; }
pipeline_unlock() { echo unlock >> "$tmp/log"; }
cmd_freeslots() { [ -n "${NOSLOT:-}" ] || printf 'fxa-auto-3\nfxa-auto-4\n'; }
cmd_label() { echo "label $*" >> "$tmp/log"; }
cmd_launch() { echo "launch $* tooling=${FXA_ALLOW_TOOLING_EDITS:-}" >> "$tmp/log"; [ -z "${BAD:-}" ] || { echo "ERROR: refusing to launch $1: 20 launches in 24 h"; return 1; }; }
jira_comment() { echo "comment $1" >> "$tmp/log"; }
log() { touch "$tmp/log"; paste -sd'|' "$tmp/log"; rm -f "$tmp/log"; }

out="$(FXA_TEAM_ACTOR=admin@example.com cmd_launch_now FXA-1 2>&1)"; rc=$?
check "a skipped ticket: lock, label inflight, launch on the first free slot with tooling allowed, unlock, comment" \
  "0|FXA-1 launched on fxa-auto-3|lock|label FXA-1 inflight|launch FXA-1 fxa-auto-3 tooling=1|unlock|comment FXA-1" "$rc|$out|$(log)"
check "the caller's env has no tooling override after it" "" "${FXA_ALLOW_TOOLING_EDITS:-}"
cmd_launch_now FXA-9 >/dev/null 2>&1; rc=$?
check "an inflight ticket: 2 (a 409), nothing done" "2|" "$rc|$(log)"
LOCKED=1 cmd_launch_now FXA-1 >/dev/null 2>&1; rc=$?
check "a pass holds the lock: 2, nothing labelled" "2|" "$rc|$(log)"
NOSLOT=1 cmd_launch_now FXA-1 >/dev/null 2>&1; rc=$?
check "no free slot: 2, unlocked, nothing labelled" "2|lock|unlock" "$rc|$(log)"
out="$(BAD=1 cmd_launch_now FXA-1 2>&1)"; rc=$?
check "a launch refusal: unlocked, labelled blocked launch_error with its reason, no comment" \
  "1|lock|label FXA-1 inflight|launch FXA-1 fxa-auto-3 tooling=1|unlock|label FXA-1 blocked launch_error ERROR: refusing to launch FXA-1: 20 launches in 24 h|yes" \
  "$rc|$(log)|$(grep -q '20 launches' <<<"$out" && echo yes)"
# The entry point runs with pipefail; freeslots prints a second batch after work, as the gce pool does.
cmd_freeslots() { printf 'fxa-auto-3\n'; sleep 0.3; printf 'fxa-auto-4\nfxa-auto-5\n'; }
out="$(set -o pipefail; FXA_TEAM_ACTOR=admin@example.com cmd_launch_now FXA-1 2>&1)"; rc=$?
check "under pipefail, a slot from a two-batch free list still launches" "0|FXA-1 launched on fxa-auto-3" "$rc|$out"; log >/dev/null
exit "$fail"
