#!/usr/bin/env bash
# _finish_merged_meanwhile: a round whose PR merged while it ran opens no second PR.
#   bash lib/finish-merged.check.sh
set -u
cd "$(dirname "$0")/.." || exit 1
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
eval "$(sed -n '/^_finish_merged_meanwhile() {/,/^}/p' lib/finish.sh)"
_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }
wt="$(mktemp -d)"; trap 'rm -rf "$wt"' EXIT
touch -t 202612102024 "$wt/.fxa-auto-prompt.txt"   # the round started at 20:24 local time
started="$(_mtime "$wt/.fxa-auto-prompt.txt")"
iso() { date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
after="$(iso $((started + 600)))" before="$(iso $((started - 600)))"
PRS='[]'
gh() { printf '%s' "$PRS"; }
run() { _finish_merged_meanwhile "$wt" fxa-1 || true; }
PRS="[{\"number\":21995,\"state\":\"MERGED\",\"mergedAt\":\"$after\",\"isCrossRepository\":false}]"
check "the PR merged while the round ran: its number" 21995 "$(run)"
PRS="[{\"number\":21995,\"state\":\"MERGED\",\"mergedAt\":\"$before\",\"isCrossRepository\":false}]"
check "a PR merged before the run started (a new run on the branch): nothing" "" "$(run)"
PRS="[{\"number\":21997,\"state\":\"OPEN\",\"mergedAt\":null,\"isCrossRepository\":false},{\"number\":21995,\"state\":\"MERGED\",\"mergedAt\":\"$after\",\"isCrossRepository\":false}]"
check "an open PR on the branch: the round updates it" "" "$(run)"
PRS="[{\"number\":7,\"state\":\"MERGED\",\"mergedAt\":\"$after\",\"isCrossRepository\":true}]"
check "a fork's PR of the same branch name does not count" "" "$(run)"
PRS=''
check "gh fails: nothing, so the push goes on" "" "$(run)"
rm -f "$wt/.fxa-auto-prompt.txt"
PRS="[{\"number\":21995,\"state\":\"MERGED\",\"mergedAt\":\"$after\",\"isCrossRepository\":false}]"
check "no prompt file (not a pipeline run): nothing" "" "$(run)"
grep -q '_finish_merged_meanwhile "$worktree" "$branch"' lib/finish.sh; check "finish_push_and_pr asks before the push" 0 $?
exit "$fail"
