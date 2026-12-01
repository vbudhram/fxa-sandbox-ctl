#!/usr/bin/env bash
# Offline check of pipeline_find_pr: a PR whose branch is a ticket a team's pipeline ran names that ticket and team.
#   bash lib/pipeline-find-pr.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
here="$(cd "$(dirname "$0")" && pwd)"
eval "$(sed -n '/^pipeline_find_pr() {/,/^}/p' "$here/pipeline.sh")"
eval "$(sed -n '/^worktree_key_for() {/,/^}/p' "$here/worktree.sh")"
_retry() { "$@"; }
pipeline_profile_names() { printf '%s\n' fxa sync-storage; }
pipeline_load() { case "$1" in fxa) PIPE_REPO_SLUG=mozilla/fxa ;; *) PIPE_REPO_SLUG=mozilla-services/syncstorage-rs ;; esac; PIPE_STATE_DIR="$tmp/$1"; }
gh() { echo "${HEAD-stor-834}"; }
mkdir -p "$tmp/fxa" "$tmp/sync-storage"; : > "$tmp/sync-storage/STOR-834.launch.log"
U=https://github.com/mozilla-services/syncstorage-rs/pull/2800
check "the pipeline's PR names its ticket and team" '{"pipeline":"STOR-834","team":"sync-storage"}' "$(pipeline_find_pr "$U")"
check "a branch no pipeline ran: nothing" "" "$(HEAD=fix-thing pipeline_find_pr "$U")"
check "a fork PR (no head from gh): nothing" "" "$(HEAD= pipeline_find_pr "$U")"
check "the same branch in another team's repo: nothing" "" "$(pipeline_find_pr https://github.com/mozilla/fxa/pull/1)"
exit "$fail"
