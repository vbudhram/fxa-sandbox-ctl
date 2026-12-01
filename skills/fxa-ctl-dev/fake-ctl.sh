#!/usr/bin/env bash
# fake-ctl.sh: a stand-in for fxa-sandbox-ctl that the dev bot can use (FXA_DEV_FAKE=1 vm.sh dev).
# No runner, no push, no PR: each session plays a script on the clock, so a test of the bot's
# Slack messages takes about two minutes and costs nothing.
#
#   task       setup 5 s, then a turn: four steps of three kinds, and a reply with Open PR
#   steer      a reply starts the same turn again. A host action in plain words (rerun CI, look at <owner/repo>,
#              merge) ends that turn with the real asks_gate's refusal, or a canned result when it passes
#   finish     wrap-up 12 s, then a draft PR event (a PR number that does not exist)
#   pr-status  CI running for FAKE_CI_S seconds (default 60), then passed
#   answer     busy (exit 3), so the bot starts a session at once
#   stacks     --repos gives each turn_end a row per repo; finish --repo opens that repo's fake PR, each
#              --repo in turn (FAKE_PR_REPOS ship a PR, default mozilla/fxa; others a diff); find-pr and --resume-from carry the PRs
#   profile    passed to the real controller, unless FAKE_PROFILES is set
#
# For the e2e harness (fxa-agent-bot/e2e), all opt-in:
#   FAKE_NOW_FILE  the clock: epoch seconds in a file that the harness moves, else the real clock
#   FAKE_TICK      the watch loop's sleep, default 1 s
#   FAKE_CTL_LOG   one JSON line per call: argv, and the text of each *-file argument
#   FAKE_MERGE_S   seconds after a repo's PR opens that it reads as merged; unset, it stays open
#   FAKE_FINISH_REFUSE  the first this many finishes refuse at once, as a busy session does
#   FAKE_DIFF_LINE one more added line in the one-repo diff (a token, to test the upload mask)
#   FAKE_COPILOT_AT  seconds after a PR opens at which Copilot reviews it ("5 60"): pr-status shows
#                  the latest review so far, and copilot-comments one comment
#   FAKE_CI_FAIL   CI fails once it is done; ci-rerun prints this text as the reason the first time for
#                  each session, then refuses. Each rerun gives the failed job a new link, as real CI does
#   FAKE_ANSWER_S  seconds the quick look takes, so a test can talk during it
#   FAKE_ANSWER    the quick look's answer text; unset, the quick look says busy (exit 3) and a session starts
#   FAKE_ANSWER_JIRA  one @@jira-draft JSON per line: the nth quick look returns line n (the last one after that)
#   FAKE_PROFILES  a JSON array of teams (profile list's shape) in place of the real controller
#   FAKE_FIND_PR_PROFILE  the team find-pr reports for the session that made the PR (default none)
#   FAKE_FIND_PR_PIPELINE find-pr reports that pipeline ticket as the PR's maker (default none)
#   FAKE_TARGET_STATE  pr-status of a thread target's PR URL: OPEN (default), MERGED or CLOSED
#   FAKE_TAPE      a recorded session to replay: {sessions: [{turns: [{steps, diff, events, end}]}]}. The nth task
#                  plays sessions[n]; its turn n ends with turns[n].end (a turn_end, question or error
#                  event as the real controller emits it; changes counts the branch so far). Past the tape: canned turns, logged as replay_exhausted.
#   FAKE_CHANGES   the canned turn_end's changes count (default 1)
#   FAKE_FINISH_FAIL  a finish ends 12 s later with this error and the session active, as a failed wrap-up does
#   FAKE_WRAP_REPLY   a finish's wrap-up turn replies with this text 6 s in (needs-input), as ctl's wrap_reply does
#   FAKE_FAIL_S       the session's state is failed from this many seconds after its start
#   FAKE_STOP_S       the session's state is stopped from this many seconds after its start, as a routine stop does
#   FAKE_ROUTINE_TASK_FAIL  task --source routine exits 1 with this error and no session, as ctl refusing the run does
#   FAKE_TASK_CAP  the first n tasks (not routine runs) exit 1 at the session cap, as ctl does when every runner is busy
#   FAKE_IDLE_S    session idle-sweep pauses a session whose last turn ended this many seconds ago, and prints "paused <key>"
#   FAKE_EVENTS_FAIL_AFTER  from that many seconds after a session's start, events exits 1 (a runner that stopped answering)
#   FAKE_ROUTINE_DONE fail: routine done exits 1, as a store error does; stopped: it answers changed false, state stopped
#   FAKE_ROUTINES  routine tick: a JSON array of the tick's runs and skips (a skip has a reason), each with
#                  env (default live) and at (the fake clock time it is due, default 0); each is answered once.
#                  routine done answers {changed, state, post, next}, once per run; posted says posted.
#                  A dependency fix run carries trigger and fix {pr, url, actor, package}, and done {state, changed,
#                  sha, why} that the tick keeps from the bot: done then answers that state (else the bot's) and fix
#                  {pr, url, sha, why}, as ctl derives them from heads.fix. A skip can carry fix {pr, url, why}.
#                  An investigation run carries investigate {key, url}, and done {posted} (default true): done answers
#                  investigate {key, url, posted}, and state failed with post false when posted is false.
set -euo pipefail
DIR="${FAKE_CTL_DIR:-$HOME/.fxa-fake-ctl}"
CI_S="${FAKE_CI_S:-60}"
PR_URL="https://github.com/mozilla/fxa/pull/999999"
all=("$@") pipe="" REAL="$(cd "$(dirname "$0")/../.." && pwd)/fxa-sandbox-ctl"
while :; do case "${1:-}" in --backend) shift 2 ;; --pipeline) pipe="$2"; shift 2 ;; *) break ;; esac; done
# profile list | profile show (with --pipeline)
profile() {
  [ -n "${FAKE_PROFILES:-}" ] || { "$REAL" "${all[@]}"; return; }
  case "${1:-}" in list) jq -c . "$FAKE_PROFILES" ;; show) jq -c --arg p "${pipe:-fxa}" '.[] | select(.profile == $p) | .private //= false' "$FAKE_PROFILES" ;; esac
}
now() { if [ -n "${FAKE_NOW_FILE:-}" ]; then cat "$FAKE_NOW_FILE"; else date +%s; fi; }
# This call's time, read once: the e2e driver moves the clock as soon as the call is logged, and a second read
# after that move put a job's start past it (78-routine-no-channel-pr waited for a finish that never ended).
AT="$(now)"
if [ -n "${FAKE_CTL_LOG:-}" ]; then
  # The bot deletes each file after the call, so keep its text here.
  _files='{}' _prev=""
  for a in "${all[@]}"; do
    case "$_prev" in --*-file) [ -f "$a" ] && _files="$(jq -c --arg k "${_prev#--}" --rawfile v "$a" '. + {($k): $v}' <<< "$_files")" ;; esac
    _prev="$a"
  done
  printf '%s\0' "$@" | jq -cRs --argjson at "$AT" --argjson files "$_files" --arg pipe "$pipe" '{at: $at, argv: (split("\u0000")[:-1]), files: $files} + (if $pipe != "" then {pipeline: $pipe} else {} end)' >> "$FAKE_CTL_LOG"
fi
get() { cat "$DIR/$1/$2" 2>/dev/null || true; }

# fake_ask <key> <steer args>   A host action asked in plain words: the fake stands in for the agent (the words
# become a host: line) and for the job (the real controller's asks_gate decides, then a canned result). The turn
# the steer started ends with that result as its reply.
fake_ask() {
  local k="$1" msg line="" adm=0 who n res slug
  # Slack sends a bare host name as a link: <http://crates.io|crates.io>.
  msg="$(sed -E 's#<https?://[^|>]*\|([^>]*)>#\1#g' "$(opt --message-file "$@")" 2>/dev/null || true)"; who="$(opt --from-name "$@")"
  case " $* " in *" --admin-words-file "*) adm=1 ;; esac
  shopt -s nocasematch
  if [[ "$msg" =~ (^|[^a-z])merge([^a-z]|$) ]]; then line="merge"
  elif [[ "$msg" =~ rerun ]]; then line="rerun-ci"

  elif [[ "$msg" =~ (look[[:space:]]at|clone|add)[[:space:]]+(https://github\.com/)?([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+) ]]; then line="add-repo ${BASH_REMATCH[3]}"; fi
  shopt -u nocasematch
  [ -n "$line" ] || return 0
  n=$(( $(grep -c . "$DIR/$k/turns") - 1 ))
  if res="$("$REAL" --pipeline "$(get "$k" team)" session ask-check "$adm" "${who:-someone}" "$line" 2>&1)" && [ "$res" = ok ]; then
    slug="${line#add-repo }"
    case "$line" in
      rerun-ci) res="done: reran the failed jobs of 1 CI run(s) on ${PR_URL}." ;;

      add-repo*) res="done: cloned ${slug} at /home/agent/${slug#*/}." ;;
    esac
  fi
  printf '%s\t%s\n' "$n" "I asked the host for \`${line}\`. ${res}" >> "$DIR/$k/says"
}

# The session's script as JSON: every event with its time, and the state now.
# Steps go to watch only; turn_end, pr and pushed go to events.
script() {
  local k="$1" t tape=null; t="$(now)"
  [ -n "${FAKE_TAPE:-}" ] && [ -n "$(get "$k" tape_idx)" ] && tape="$(jq -c --argjson i "$(get "$k" tape_idx)" '.sessions[$i] // null' "$FAKE_TAPE")"
  jq -n --argjson now "$t" --argjson t0 "$(get "$k" t0)" --arg turns "$(get "$k" turns)" --argjson tape "$tape" \
    --arg fins "$(get "$k" fins)" --arg repos "$(get "$k" repos)" --arg over "$(get "$k" over)" --arg pr "$PR_URL" \
    --arg says "$(get "$k" says)" --argjson ch "${FAKE_CHANGES:-1}" --arg prs "${FAKE_PR_REPOS:-mozilla/fxa}" --arg ferr "${FAKE_FINISH_FAIL:-}" --arg failat "${FAKE_FAIL_S:-}" --arg stopat "${FAKE_STOP_S:-}" --arg wr "${FAKE_WRAP_REPLY:-}" '
    def url($s): if $s == "" then $pr else "https://github.com/\($s)/pull/999999" end;
    ($turns | split("\n") | map(select(. != "") | tonumber)) as $ts
    | ($says | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries) as $say
    | ($fins | split("\n") | map(select(. != "") | split(" ") | {at: (.[0] | tonumber), mode: .[1], slug: (if .[2] == "-" then "" else .[2] end)})) as $fs
    | ($repos | split(",") | map(select(. != ""))) as $rs
    | [ $ts | to_entries[] | .value as $T | .key as $n | ($tape.turns[$n] // null) as $tt
        | (if $tt then (($tt.steps // []) as $st | $st | to_entries[] | {at: ($T + 1 + (.key * 7 / ([$st | length, 1] | max) | floor)), ev: {type: "step", text: .value}})
           else {at: ($T + 1), ev: {type: "step", text: "Reading packages/fxa-settings/src/index.tsx"}},
                {at: ($T + 3), ev: {type: "step", text: "Running grep -rn useAccount packages/fxa-settings/src"}},
                {at: ($T + 5), ev: {type: "step", text: "Editing packages/fxa-settings/src/index.tsx"}},
                {at: ($T + 7), ev: {type: "step", text: "Running yarn test index"}} end),
          (if $tt and (($tt.diff // []) | length == 0) then empty else
           {at: ($T + 6), ev: {type: "diffstat", files: (if $tt then $tt.diff else [{file: "a.ts", added: 3, removed: 1}, {file: "b.ts", added: 2, removed: 0}, {file: "c.ts", added: 1, removed: 1}] end)}} end),
          (($tt.events // [])[] | {at: ($T + 9), ev: .}),
          {at: ($T + 10), ev: (if $tt then {type: "turn_end", status: "ready", changes: (if [$tape.turns[0:$n + 1][] | (.diff // []) | length > 0] | any then 1 else 0 end), cost: (0.1 * ($n + 1))} + $tt.end else {type: "turn_end", status: "ready", changes: $ch, cost: (0.1 * ($n + 1)),
            text: ($say[$n | tostring] // "Fake turn \($n + 1): I changed one file and the test passes. Tap Open PR, or reply to steer.")} end
            + (if ($rs | length) == 0 then (if any($fs[]; .slug == "" and .at < $T and (.mode | startswith("pr"))) then {pr: $pr} else {} end)
               else {trees: [$rs[] as $s | {name: ($s | split("/")[1] | ascii_downcase), slug: $s, changes: 1,
                 out: (if $prs | split(",") | index($s) then "pr" else "diff" end),
                 pr: (if any($fs[]; .slug == $s and .at < $T and (.mode | startswith("pr"))) then url($s) else null end)}]} end)
            | if .type != "turn_end" then del(.changes, .pr, .trees) else . end)} ]
      + [$fs[] | select(.mode == "fail") | {at: (.at + 12), ev: {type: "error", text: $ferr}}]
      + (if $wr == "" then [] else [$fs[] | {at: (.at + 6), ev: {type: "turn_end", status: "needs-input", text: $wr}}] end)
      + [$fs[] | select(.mode == "pr" or .mode == "push") | {at: (.at + 12), ev: ((if .mode == "push" then
          {type: "pushed", branch: "agent-fake", url: "https://github.com/\(if .slug == "" then "mozilla/fxa" else .slug end)/compare/main...agent-fake?expand=1", notes: []}
          else {type: "pr", url: url(.slug), updated: false, notes: [], summary: null} end) + (if .slug == "" then {} else {repo: .slug} end))}]
    | map(select(.at <= $now)) | sort_by(.at) as $evs
    | ($ts | map(select(. <= $now and $now < . + 10)) | length > 0) as $inturn
    | (if $over != "" then $over elif $failat != "" and $now >= $t0 + ($failat | tonumber) then "failed"
       elif $stopat != "" and $now >= $t0 + ($stopat | tonumber) then "stopped" elif $now < $t0 + 5 then "starting"
       elif any($fs[]; (.mode == "pr" or .mode == "push" or .mode == "fail") and $now < .at + 12) then "wrapping" else "active" end) as $state
    | {now: $now, state: $state, inturn: $inturn, evs: $evs, t0: $t0,
       exhausted: (if $tape then [$ts[] | select(. + 10 <= $now)] | length - ($tape.turns | length) else 0 end)}'
}

events() {
  local k="$1" since="${3:-0}" sc
  [ -f "$DIR/$k/t0" ] || { jq -n --argjson c "$since" '{cursor: $c, state: "stopped", events: []}'; return; }
  # FAKE_EVENTS_FAIL_AFTER=<s>: from that long after the start, every poll fails, as when the runner stops answering.
  [ -z "${FAKE_EVENTS_FAIL_AFTER:-}" ] || [ "$AT" -lt $(( $(cat "$DIR/$k/t0") + FAKE_EVENTS_FAIL_AFTER )) ] || { echo "ERROR: ssh to the runner timed out" >&2; exit 1; }
  sc="$(script "$k")"
  # A run that went past the tape: say so once, so the results show where it left the recording.
  if [ "$(jq .exhausted <<< "$sc")" -gt 0 ] && [ ! -f "$DIR/$k/exhausted" ] && [ -n "${FAKE_CTL_LOG:-}" ]; then
    touch "$DIR/$k/exhausted"; jq -nc --arg k "$k" --argjson n "$(jq .exhausted <<< "$sc")" '{replay_exhausted: $n, session: $k}' >> "$FAKE_CTL_LOG"
  fi
  jq --argjson since "$since" '
    (.evs | map(select(.ev.type != "step" and .ev.type != "diffstat") | .ev)) as $e
    | (.evs | map(select(.ev.type == "step")) | last | .ev.text) as $last
    | {cursor: ($e | length), state, events: $e[$since:],
       activity: {busy: (.state == "starting" or .state == "wrapping" or (.state == "active" and .inturn)),
                  host: (.state == "wrapping"),
                  text: (if .state == "wrapping" then "Reviewing the change, then the title and body"
                         elif .state == "active" and .inturn then $last else null end)},
       boot: (if .now - .t0 > 600 then null else
              {steps: [{step: "cloning the runner", s: 2}, {step: "restoring the snapshot", s: 3}]
                , total: 5, done: (.state != "starting")} end)}' <<< "$sc"
}

# prstatus <key> [--repo <slug>]
prstatus() {
  local s="${3:--}" f u="$PR_URL"; f="$(get "$1" fins | awk -v s="$s" '$3 == s && $2 ~ /^pr/ {print $1; exit}')"
  [ "$s" = - ] || u="https://github.com/$s/pull/999999"
  [ -n "$f" ] && [ "$(now)" -ge $(( f + 12 )) ] || { echo null; return; }
  local st=OPEN; [ -n "${FAKE_MERGE_S:-}" ] && [ "$(now)" -ge $(( f + 12 + FAKE_MERGE_S )) ] && st=MERGED
  local o rv=""; for o in ${FAKE_COPILOT_AT:-}; do [ "$(now)" -ge $(( f + 12 + o )) ] && rv="$(( f + 12 + o ))"; done  # the latest only, like latestReviews
  jq -n --arg u "$u" --arg st "$st" --argjson ci "$(( $(now) - f - 12 < CI_S ? 0 : 1 ))" --arg rv "$rv" \
    --arg fail "${FAKE_CI_FAIL:-}" --arg n "$( [ -e "$DIR/$1/reran" ] && echo 2 || echo 1)" \
    '{state: $st, draft: ($st == "OPEN"), url: $u, ci: (if $ci == 0 then "running" elif $fail != "" then "fail" else "pass" end), running: ($ci == 0),
      reviews: [$rv | splits(" ") | select(. != "") | {login: "copilot-pull-request-reviewer", state: "COMMENTED", at: (tonumber | todate)}],
      mergeable: "MERGEABLE", jira: null, infra: []}
    + (if $ci == 1 and $fail != "" then {failing: ["unit"], links: ["https://ci.example.com/job/\($n)"]} else {failing: [], links: []} end)'
}

opt() { local want="$1"; shift; while [ $# -gt 0 ]; do [ "$1" = "$want" ] && { echo "${2:-}"; return; }; shift; done; }

cmd="${1:-}"; shift || true
case "$cmd" in
  task) k="$(opt --id "$@")"; [[ "$k" =~ ^agent-[a-z0-9]+$ ]] || { echo "fake-ctl: task needs --id" >&2; exit 1; }
    # A routine run's task that ctl refuses (a bad row, a cap, a team mismatch) leaves the run with no session.
    if [ "$(opt --source "$@")" != routine ] && [ -n "${FAKE_TASK_CAP:-}" ]; then
      mkdir -p "$DIR"; c="$(cat "$DIR/cap_refused" 2>/dev/null || echo 0)"
      [ "$c" -ge "$FAKE_TASK_CAP" ] || { echo $(( c + 1 )) > "$DIR/cap_refused"; echo "ERROR: 4 sessions running, cap 4 (FXA_SESSION_MAX)" >&2; exit 1; }
    fi
    if [ "$(opt --source "$@")" = routine ]; then
      [ -z "${FAKE_ROUTINE_TASK_FAIL:-}" ] || { echo "ERROR: ${FAKE_ROUTINE_TASK_FAIL}" >&2; exit 1; }
      mkdir -p "$DIR"; echo "$k" > "$DIR/routine-session-$(opt --routine-run "$@")"
    fi
    mkdir -p "$DIR/$k"; t="$AT"; echo "$t" > "$DIR/$k/t0"; echo $(( t + 5 )) > "$DIR/$k/turns"; echo "${pipe:-fxa}" > "$DIR/$k/team"
    # A tape: the nth task plays the tape's nth session.
    [ -n "${FAKE_TAPE:-}" ] && { n="$(find "$DIR" -path '*/agent-*/tape_idx' | wc -l | tr -d ' ')"; echo "$n" > "$DIR/$k/tape_idx"; }
    # A routine run's owner is its sentinel, from the run row in the real controller.
    if [ "$(opt --source "$@")" = routine ]; then echo "routine:${pipe:-fxa}/$(opt --routine-run "$@")" > "$DIR/$k/owner"; else opt --owner "$@" > "$DIR/$k/owner"; fi
    r="$(opt --repos "$@")"; from="$(opt --resume-from "$@")"; co="$(opt --checkout "$@")"
    # A resume carries the repos and PRs; carried PRs are not announced again.
    if [[ "$from" =~ ^agent-[a-z0-9]+$ ]]; then [ -n "$r" ] || r="$(get "$from" repos)"
      get "$from" fins | awk '{sub(/-c$/, "", $2); print $1, $2 "-c", $3}' > "$DIR/$k/fins"; fi
    # Like the real task: a team with default repos starts a stack without a pick.
    [ -z "$r" ] && [ -n "$pipe" ] && r="$(all=(--pipeline "$pipe" profile show); profile show 2>/dev/null | jq -r '(.defaults // []) | join(",")' || true)"
    [ -z "$r" ] && [[ "$co" =~ ^https://github\.com/([^/]+/[^/]+)/pull/ ]] && r="${BASH_REMATCH[1]}"
    echo "$r" > "$DIR/$k/repos"; echo "started $k (fake)" ;;
  # Like the real steer: during a turn (or the boot) the message waits, and its turn starts when that one ends.
  steer) k="$1"; t="$AT"; last="$(sort -n "$DIR/$k/turns" | tail -1)"
    if [ -z "$(get "$k" over)" ] && [ "$t" -lt $(( last + 10 )) ]; then echo $(( last + 10 )) >> "$DIR/$k/turns"; echo queued
    else echo "$t" >> "$DIR/$k/turns"; fi
    fake_ask "$@"
    rm -f "$DIR/$k/over" ;;
  events) events "$@" ;;
  watch) k="$1"; n=0
    # Like the real watch: it stays open between turns, and each step prints once.
    for _ in $(seq 1 1800); do
      out="$(script "$k" | jq -c '[.evs[] | select(.ev.type == "step" or .ev.type == "diffstat" or .ev.type == "turn_end") | if .ev.type == "turn_end" then {type: "result"} else .ev end]')"
      jq -c --argjson n "$n" '.[$n:][]' <<< "$out"; n="$(jq length <<< "$out")"
      sleep "${FAKE_TICK:-1}"
    done ;;
  finish) k="$(opt --session "$@")"; [ -f "$DIR/$k/t0" ] || { echo "ERROR: no session $k" >&2; exit 1; }
    if [ "$(cat "$DIR/$k/refused" 2>/dev/null | wc -l)" -lt "${FAKE_FINISH_REFUSE:-0}" ]; then
      echo x >> "$DIR/$k/refused"; echo "ERROR: $k is busy; try again in a moment" >&2; exit 1; fi
    m=pr; case " $* " in *" --no-pr "*) m=push ;; esac; [ -z "${FAKE_FINISH_FAIL:-}" ] || m=fail
    ss="$(a=("$@"); for i in "${!a[@]}"; do [ "${a[$i]}" = --repo ] && echo "${a[$((i + 1))]:-}"; done; true)"; ss="${ss:--}"
    # Several --repo: each repo's wrap-up takes 12 s, one after another, as the real job does.
    n=0; for s in $ss; do
      get "$k" fins | awk -v s="$s" '$3 == s && $2 != "fail" {f=1} END {exit !f}' && { echo "ERROR: the fake opens one PR per repo" >&2; exit 1; }
      echo "$(( AT + 12 * n )) $m $s" >> "$DIR/$k/fins"; n=$((n + 1))
    done ;;
  stop) echo stopped > "$DIR/$1/over" ;;
  # FAKE_INTERRUPT_FAILS=1: the interrupt fails, as when the runner does not answer.
  interrupt) [ -n "${FAKE_INTERRUPT_FAILS:-}" ] && exit 1; k="$1"; last="$(sort -n "$DIR/$k/turns" 2>/dev/null | tail -1)"
    [ -n "$last" ] && [ "$(now)" -lt $(( last + 10 )) ] && echo interrupted || true ;;
  diff) s="$(opt --repo "$@")"; [ -n "$s" ] && { n="$(printf %s "${s#*/}" | tr A-Z a-z)"; printf -- '--- a/%s/README.md\n+++ b/%s/README.md\n@@ -1 +1 @@\n-old line\n+new line (fake)\n' "$n" "$n"; exit 0; }
    printf -- '--- a/packages/fxa-settings/src/index.tsx\n+++ b/packages/fxa-settings/src/index.tsx\n@@ -1 +1 @@\n-old line\n+new line (fake)\n'
    [ -z "${FAKE_DIFF_LINE:-}" ] || printf '+%s\n' "$FAKE_DIFF_LINE" ;;
  media) ;;
  answer) sleep "${FAKE_ANSWER_S:-0}"; [ -n "${FAKE_ANSWER:-}" ] || exit 3
    # The quick look's stream (ctl.js askStream): steps, then the answer.
    jq -nc '{type: "step", text: "Reading packages/fxa-settings/src/components/FormVerifyCode/index.tsx"}'
    n=$(( $(cat "$DIR/answers" 2>/dev/null || echo 0) + 1 )); mkdir -p "$DIR"; echo "$n" > "$DIR/answers"
    j="$(printf '%s\n' "${FAKE_ANSWER_JIRA:-}" | sed -n "${n}p;\$p" | head -1 || true)"
    jq -nc --arg a "$FAKE_ANSWER" --arg id "$(opt --id "$@")" --arg j "$j" '{type: "answer", id: $id, answer: $a, question: null, upgrade: null,
      jira_draft: ($j | fromjson? // null), secs: 3, run_ms: 3000, api_ms: 2500, cost_usd: 0.01, turns: 2, error: null}' ;;
  profile) profile "$@" ;;
  routine) sub="${1:-}"; shift || true; mkdir -p "$DIR"; touch "$DIR/routine-answered"
    case "$sub" in
      tick) [ -n "${FAKE_ROUTINES:-}" ] || { echo '{"runs":[],"skips":[]}'; exit 0; }
        # investigate.from "@first": the first session of the scenario, as a Slack session's host: investigate names it;
        # the run waits until that session exists.
        jq -c --arg env "$(opt --env "$@")" --argjson now "$(now)" --rawfile seen "$DIR/routine-answered" --arg first "$(ls -tr "$DIR" | grep -m1 '^agent-' || true)" '
          ($seen | split("\n")) as $d
          | map(select((.env // "live") == $env and (.at // 0) <= $now and ((.run | tostring) as $r | $d | index($r) | not))
            | select(.investigate.from != "@first" or $first != "") | del(.env, .at)
            | if .investigate.from == "@first" then .investigate.from = $first else . end)
          | {runs: map(select(.reason == null)), skips: map(select(.reason != null))}' "$FAKE_ROUTINES" > "$DIR/tick.out"
        jq -r '.runs[], .skips[] | .run' "$DIR/tick.out" >> "$DIR/routine-answered"
        jq -c '.runs[] | select(.fix) | {run, fix, done}' "$DIR/tick.out" | while read -r l; do echo "$l" > "$DIR/routine-fix-$(jq -r .run <<< "$l")"; done
        jq -c '.runs[] | select(.investigate) | {run, investigate, done}' "$DIR/tick.out" | while read -r l; do echo "$l" > "$DIR/routine-inv-$(jq -r .run <<< "$l")"; done
        jq -c '(.runs, .skips) |= map(del(.done))' "$DIR/tick.out" ;;
      done) run="${1:-}"
        case "${FAKE_ROUTINE_DONE:-}" in fail) echo "ERROR: the routine store did not answer (busy or failed); nothing changed, try again" >&2; exit 1 ;;
          stopped) jq -nc --argjson n "$(( $(now) + 86400 ))" '{changed: false, state: "stopped", post: false, next: $n}'; exit 0 ;; esac
        # Like the real one: done names the run's own session, or none for a run that has none.
        sess="$(opt --session "$@")"; [ "$sess" = "$(cat "$DIR/routine-session-$run" 2>/dev/null)" ] \
          || { echo "ERROR: routine run ${run} is not session ${sess:-(none)}'s" >&2; exit 1; }
        if [ -f "$DIR/routine-fix-$run" ]; then first=false
          [ -f "$DIR/routine-done-$run" ] || { first=true; opt --state "$@" > "$DIR/routine-done-$run"; }
          jq -c --arg s "$(cat "$DIR/routine-done-$run")" --argjson first "$first" --argjson n "$(( $(now) + 86400 ))" --argjson p "${FAKE_ROUTINE_POST:-true}" '
            ($first and .done.changed != false) as $c
            | {changed: $c, state: (.done.state // $s), post: ($c and $p), next: $n, fix: {pr: .fix.pr, url: .fix.url, sha: .done.sha, why: .done.why}}' "$DIR/routine-fix-$run"
          exit 0
        fi
        [ -f "$DIR/routine-done-$run" ] && { jq -nc --arg s "$(cat "$DIR/routine-done-$run")" '{changed: false, state: $s, post: false, next: null}'; exit 0; }
        if [ -f "$DIR/routine-inv-$run" ]; then
          a="$(jq -c --arg s "$(opt --state "$@")" '((.done.posted != false) and $s == "report") as $p
            | {changed: true, state: (if $p or $s != "report" then $s else "failed" end), post: $p, next: null, investigate: {key: .investigate.key, url: .investigate.url, posted: $p}}' \
            "$DIR/routine-inv-$run")"
          jq -r .state <<< "$a" > "$DIR/routine-done-$run"; echo "$a"; exit 0
        fi
        opt --state "$@" > "$DIR/routine-done-$run"
        # FAKE_ROUTINE_REPORT: ctl's own report (a security review's ticket keys), which the bot posts in place of the agent's.
        jq -nc --arg s "$(opt --state "$@")" --argjson n "$(( $(now) + 86400 ))" --argjson p "${FAKE_ROUTINE_POST:-true}" --arg r "${FAKE_ROUTINE_REPORT:-}" \
          '{changed: true, state: $s, post: $p, next: $n} + (if $r == "" then {} else {report: $r} end)' ;;
      posted) echo "posted ${1:-}" ;;
      *) echo "fake-ctl: routine $sub is not faked" >&2; exit 1 ;;
    esac ;;
  jira-card) echo null ;;
  errors) case "${1:-}" in --json) echo '[]' ;; esac ;;
  session) sub="${1:-}"; shift || true
    case "$sub" in
      # A thread target's PR (pr-status <key> <url>): FAKE_TARGET_STATE, else open.
      pr-status) if [[ "${2:-}" == https://* ]]; then jq -nc --arg u "$2" --arg st "${FAKE_TARGET_STATE:-OPEN}" '{state: $st, url: $u, draft: false, ci: "pass", running: false, reviews: [], mergeable: "MERGEABLE", jira: null, infra: [], failing: [], links: []}'
        else prstatus "$@"; fi ;;
      target-end) echo 0 ;;
      run-pr) echo "${FAKE_RUN_PR:-}" ;;
      find-pr) [ -n "${FAKE_FIND_PR_PIPELINE:-}" ] && { jq -nc --arg k "$FAKE_FIND_PR_PIPELINE" '{pipeline: $k, team: "fxa"}'; exit 0; }
        for d in "$DIR"/agent-*; do k="${d##*/}"
          get "$k" fins | while read -r _ m s; do case "$m" in pr*) [ "$s" = - ] && u="$PR_URL" || u="https://github.com/$s/pull/999999"
            [ "$u" = "$1" ] && echo "$(get "$k" t0) $k"; esac; done; done | sort -rn | awk 'NR == 1 {print $2}' | {
          read -r k || { echo null; exit 0; }
          jq -nc --arg k "$k" --arg o "$(get "$k" owner)" --arg over "$(get "$k" over)" --arg p "${FAKE_FIND_PR_PROFILE:-}" \
            '{key: $k, state: (if $over == "" then "active" else $over end), profile: $p, thread: null, owner: $o, live: ($over == "")}'; } ;;
      pause) echo paused > "$DIR/$1/over" ;;
      ci-rerun) [ -n "${FAKE_CI_FAIL:-}" ] && [ ! -e "$DIR/$1/reran" ] || exit 1
        touch "$DIR/$1/reran"; echo "$FAKE_CI_FAIL" ;;
      copilot-comments) [ -n "${FAKE_COPILOT_AT:-}" ] || { echo '[]'; exit 0; }
        jq -nc '[{path: "packages/fxa-settings/src/index.tsx", line: 1, body: "Fake Copilot: this line needs a null check."}]' ;;
      history|review-comments) echo '[]' ;;
      summary|cost|plan|thread-usage) echo null ;;
      idle-sweep) [ -n "${FAKE_IDLE_S:-}" ] || exit 0
        for d in "$DIR"/agent-*; do
          k="${d##*/}"; [ -d "$d" ] && [ -z "$(get "$k" over)" ] || continue
          last="$(sort -n "$d/turns" 2>/dev/null | tail -1)"; [ -n "$last" ] || continue
          [ "$(now)" -lt $(( last + 10 + FAKE_IDLE_S )) ] || { echo paused > "$d/over"; echo "paused $k"; }
        done ;;
      prune|attach|pr-ready) ;;
      # Jira drafts: one fixed draft; each call is in the call log, which is what a scenario checks.
      # A change ({key, ...} on stdin) comes back as a frozen change.
      jira-draft) in='{}'; [ "${2:-}" != --stdin ] || in="$(cat)"
        jq -c --arg s "$(printf 'a%.0s' $(seq 64))" 'if has("key") then {project: "FXA", op: "change"} + . + {sha: $s, dups: []}
          else {project: "FXA", type: "Bug", summary: "Sign-in times out on slow networks", description: "The auth client waits 5 s.", sha: $s, dups: []} end' <<< "$in" ;;
      jira-file) echo FXA-4242 ;;
      jira-edit) cat > /dev/null; echo "edited ${2:-}" ;;
      jira-undo|jira-queue) echo "done ${2:-}" ;;
      *) echo "fake-ctl: session $sub is not faked" >&2; exit 1 ;;
    esac ;;
  *) echo "fake-ctl: $cmd is not faked" >&2; exit 1 ;;
esac
