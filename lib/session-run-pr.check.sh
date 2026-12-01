#!/usr/bin/env bash
# Offline check of session run-pr: an Actions run link gives the one open PR of the run's branch.
#   bash lib/session-run-pr.check.sh
set -u
fail=0
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
here="$(cd "$(dirname "$0")" && pwd)"
eval "$(sed -n '/^session_run_pr() {/,/^}/p' "$here/session.sh")"
_retry() { "$@"; }
# gh, stubbed: the run is on fork:stor-834; PRS is the jq result for the pulls query.
gh() { case "$*" in *actions/runs/7*) echo "fork:stor-834" ;; *actions/runs/*) return 1 ;;
  *"head=fork:stor-834"*) echo "${PRS:-}" ;; *) echo "unexpected: $*" ;; esac; }
check "one open PR from the run's branch" "https://github.com/o/r/pull/2800" "$(PRS=https://github.com/o/r/pull/2800 session_run_pr o/r 7)"
check "no open PR: empty" "" "$(session_run_pr o/r 7)"
check "a run gh cannot read fails" "1" "$(session_run_pr o/r 8 >/dev/null; echo $?)"
exit "$fail"
