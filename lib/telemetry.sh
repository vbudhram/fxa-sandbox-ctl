#!/bin/bash
# telemetry.sh: token, cost, and run accounting for a pipeline.
#
# Reference data only. Nothing here reaches Jira or a PR.
#
# Public API:
#   telemetry_usage KEY     Token and model usage read out of the VM
#   telemetry_record KEY    Append one run to the event log, then roll up
#   telemetry_costs         Rebuild the per-issue rollup from the event log

[ -n "${_FXA_TELEMETRY_LOADED:-}" ] && return 0
_FXA_TELEMETRY_LOADED=1

# jq that sums a Claude Code transcript. Runs inside the VM.
read -r -d '' _TELEMETRY_REMOTE <<'REMOTE' || true
f=$(ls -t ~/.claude/projects/*/*.jsonl 2>/dev/null | head -1); [ -n "$f" ] || { echo "{}"; exit 0; }
jq -s "[.[] | select(.message.usage != null)] as \$m
  | { messages: (\$m|length),
      model: (\$m|map(.message.model)|unique-[null,\"<synthetic>\"]|first),
      input: (\$m|map(.message.usage.input_tokens // 0)|add),
      output: (\$m|map(.message.usage.output_tokens // 0)|add),
      cache_write: (\$m|map(.message.usage.cache_creation_input_tokens // 0)|add),
      cache_read: (\$m|map(.message.usage.cache_read_input_tokens // 0)|add) }" "$f"
REMOTE

# jq that sums the stream-json transcript the launcher pulls back into the slot
# as .fxa-auto-claude.jsonl. The `result` event carries per-model totals for the
# whole run (modelUsage), which is the authoritative count and includes subagent
# models. A run that died before its result event falls back to summing the
# assistant messages, which undercounts subagents but is never empty.
read -r -d '' _TELEMETRY_LOCAL <<'LOCAL' || true
def sum_models: to_entries | map(.value) |
  { input: (map(.inputTokens//0)|add), output: (map(.outputTokens//0)|add),
    cache_write: (map(.cacheCreationInputTokens//0)|add), cache_read: (map(.cacheReadInputTokens//0)|add) };
[.[] | select(.type=="result" and .modelUsage != null)] as $r
| if ($r|length) > 0 then
    ($r | map(.modelUsage) | add) as $mu
    # modelUsage has no 1-hour split: take each model's 1-hour cache writes from its assistant messages,
    # once per message id (a message with several content blocks comes once per block).
    | ([.[] | select(.type=="assistant" and .message.usage != null)] | group_by(.message.id) | map(.[-1]) | group_by(.message.model)
       | map({key: .[0].message.model, value: (map(.message.usage.cache_creation.ephemeral_1h_input_tokens//0)|add)}) | from_entries) as $h1
    | ($mu | sum_models) + {
        messages: ($r|map(.num_turns//0)|add), model: ($mu|to_entries|max_by(.value.costUSD//0)|.key),
        cache_write_1h: ($h1 | map(.) | add // 0),
        models: ($mu | to_entries | map(.key as $k | .value as $u | {key: $k, value: {input:($u.inputTokens//0), output:($u.outputTokens//0),
                   cache_write:($u.cacheCreationInputTokens//0), cache_write_1h:($h1[$k]//0), cache_read:($u.cacheReadInputTokens//0),
                   cost_reported:($u.costUSD//0)}}) | from_entries),
        agent_ms: ($r|map(.duration_ms//0)|add), source: "result" }
  else
    [.[] | select(.type=="assistant" and .message.usage != null and .message.model != "<synthetic>")] as $m
    | { messages: ($m|length), model: ($m|map(.message.model)|unique|first),
        input: ($m|map(.message.usage.input_tokens//0)|add), output: ($m|map(.message.usage.output_tokens//0)|add),
        cache_write: ($m|map(.message.usage.cache_creation_input_tokens//0)|add),
        cache_write_1h: ($m|map(.message.usage.cache_creation.ephemeral_1h_input_tokens//0)|add),
        cache_read: ($m|map(.message.usage.cache_read_input_tokens//0)|add), source: "assistant-sum" }
  end
LOCAL

# jq for Claude Code's session transcript (.fxa-auto-session.jsonl, fetched at
# handoff). One line per message with FINAL usage. Dedupe on message id: a
# message with several content blocks appears once per block.
read -r -d '' _TELEMETRY_SESSION <<'SESSION' || true
[.[] | select(.type=="assistant" and .message.usage != null and .message.model != "<synthetic>")]
| group_by(.message.id) | map(.[-1])
| group_by(.message.model) | map({key: .[0].message.model, value: {
    input: (map(.message.usage.input_tokens//0)|add), output: (map(.message.usage.output_tokens//0)|add),
    cache_write: (map(.message.usage.cache_creation_input_tokens//0)|add), cache_read: (map(.message.usage.cache_read_input_tokens//0)|add),
    cache_write_1h: (map(.message.usage.cache_creation.ephemeral_1h_input_tokens//0)|add), n: length }}) | from_entries as $models
| ($models | to_entries | map(.value)) as $v
| { messages: ($v|map(.n)|add), model: ($models|to_entries|max_by(.value.output)|.key),
    input: ($v|map(.input)|add), output: ($v|map(.output)|add),
    cache_write: ($v|map(.cache_write)|add), cache_read: ($v|map(.cache_read)|add),
    models: ($models | with_entries(.value |= del(.n))), source: "session" }
SESSION

# jq for a Codex session log (~/.codex/sessions/.../rollout-*.jsonl). The
# token_count events carry the CUMULATIVE total, so the last one is the run.
# OpenAI's input_tokens includes the cached part; split it so the row means the
# same thing as a Claude row: input = uncached, cache_read = cached.
read -r -d '' _TELEMETRY_CODEX <<'CODEX' || true
([.[] | select(.type=="turn_context")] | last | .payload.model // "codex") as $model
| ([.[] | select(.type=="event_msg" and .payload.type=="token_count" and .payload.info.total_token_usage != null)]) as $tc
| ($tc | last | .payload.info.total_token_usage // {}) as $u
| { input: (($u.input_tokens//0) - ($u.cached_input_tokens//0)), output: ($u.output_tokens//0),
    cache_write: ($u.cache_write_input_tokens//0), cache_read: ($u.cached_input_tokens//0) } as $t
| { messages: ($tc|length), model: $model } + $t + { models: { ($model): $t }, source: "codex-session" }
CODEX

# telemetry_slot_reset <slot>   Empty the last run's transcripts before a launch: a run that
#   fetches none of its own then records nothing, not the last ticket's tokens again.
telemetry_slot_reset() {
  local f; for f in .fxa-auto-session.jsonl .fxa-auto-claude.jsonl .fxa-auto-claude.log; do slot_write "$1/$f" < /dev/null 2>/dev/null || true; done
}

# telemetry_usage <KEY>
#   Prefer the transcript copy in the slot: on GCE the runner is deleted the
#   moment the PR opens, so the VM path only works mid-run. Fall back to the VM.
telemetry_usage() {
  pipeline_require || return 1
  local key="${1:-}"; [ -n "$key" ] || { echo "ERROR: usage needs <KEY>" >&2; return 1; }
  local wt f
  if wt="$(_telemetry_worktree_for_key "$key")"; then
    f="${wt}/.fxa-auto-session.jsonl"
    if [ -s "$f" ]; then
      if grep -q '"token_count"' "$f"; then jq -s "$_TELEMETRY_CODEX" "$f" 2>/dev/null && return 0
      else jq -s "$_TELEMETRY_SESSION" "$f" 2>/dev/null && return 0; fi
    fi
    f="${wt}/.fxa-auto-claude.jsonl";  [ -s "$f" ] && jq -s "$_TELEMETRY_LOCAL" "$f" 2>/dev/null && return 0
  fi
  local name; name="$(worktree_branch_for "$key")" || return 1
  agent_ssh_exec "$name" "$_TELEMETRY_REMOTE" 2>/dev/null || { echo '{"error":"no-transcript"}'; return 1; }
}

# List pricing in USD per 1M tokens: input, output, cache_write, cache_read.
# Priced at record time, because reconstructing later means guessing which
# pricing applied on the day. Source: platform.claude.com/docs/en/about-claude/pricing
# (read 2026-09-01). cache_write is the 5-minute rate (1.25x input); a 1-hour write is priced 2x input where it is counted.
#
# Order matters: the fable-5-1 row must precede the fable-5 glob. Fable 5.1 is
# the one model whose cache reads are 0.025x input, not 0.1x. Likewise opus-5-5
# must precede the opus-5 glob, and sonnet-5-5 the sonnet-5 one: its cache reads
# are 0.05x input. Haiku 5.5 bills prompts over 100K at 5x; this sums tokens
# across calls, so it uses the base rate (the proxy prices each call).
_telemetry_price_for() {
  case "$1" in
    claude-fable-5-2*) echo "8.00 40.00 10.00 0.20" ;;
    claude-fable-5-1*) echo "10.00 50.00 12.50 0.25" ;;
    claude-fable-5*)   echo "10.00 50.00 12.50 1.00" ;;
    claude-opus-5-5*)  echo "4.00 20.00 5.00 0.20" ;;
    claude-opus-5*)    echo "5.00 25.00 6.25 0.50" ;;
    claude-sonnet-5-5*) echo "2.00 10.00 2.50 0.10" ;;
    claude-sonnet-5*)  echo "2.00 10.00 2.50 0.20" ;;
    claude-haiku-5-5*) echo "0.10  0.50 0.125 0.01" ;;
    claude-haiku-4-5*) echo "1.00  5.00 1.25 0.10" ;;
    # OpenAI list prices, developers.openai.com/api/docs/pricing (read 2026-09-15):
    # input 10, output 50, cache write 12.50, cached input 1.00.
    gpt-6-astra*)      echo "10.00 50.00 12.50 1.00" ;;
    *) echo "" ;;
  esac
}

# Which pool worktree holds this ticket's branch. Do not assume the first slot:
# that records a slot-2 ticket against another ticket's HEAD.
# runner_tool_check <KEY> [<transcript>]   A run whose tool output shows a binary built for another CPU (an x86-64
# tool on an arm64 runner) records an error: the agent works around it, so nothing else shows the broken image.
runner_tool_check() {
  local f="${2:-}" hit wt
  [ -n "$f" ] || { wt="$(_telemetry_worktree_for_key "$1" 2>/dev/null)" && f="${wt}/.fxa-auto-claude.jsonl"; } || return 0
  hit="$(grep -oE '[A-Za-z0-9_./-]+: (cannot execute binary file: )?[Ee]xec format error|[A-Za-z0-9_./-]+: 1: Syntax error: \\"\(\\" unexpected' "$f" 2>/dev/null | head -1 || true)"
  [ -n "$hit" ] || return 0
  errors_record pipeline runner_tool "$1" runner "a runner tool is not built for the runner's CPU: ${hit//\\/}"
}

_telemetry_worktree_for_key() {
  local br root parent slot path
  br="$(worktree_branch_for "$1")" || return 1
  root="$(worktree_repo_root)" || return 1
  parent="$(dirname "$root")"
  while IFS= read -r slot; do
    [ -z "$slot" ] && continue
    path="${parent}/${slot}"
    if [ "$(git -C "$path" rev-parse --abbrev-ref HEAD 2>/dev/null)" = "$br" ]; then
      printf '%s\n' "$path"; return 0
    fi
  done <<< "$(worktree_pool_slot_names)"
  return 1
}

# _telemetry_strictness <worktree> <base-ref>   (changed paths on stdin)
#   "strict", "loose", "mixed", or "" when no source file changed. A file is
#   strict when it is .ts/.tsx and its package's tsconfig.json on the base ref
#   does not turn `strict` or `noImplicitAny` off (tsconfig.base.json sets
#   strict: true, so unset means strict). Plain .js is loose. Read at record
#   time so a month of runs can answer whether strict packages cost fewer
#   feedback rounds.
_telemetry_strictness() {
  local wt="$1" base="$2" f pkg cfg n_strict=0 n_loose=0
  while IFS= read -r f; do
    case "$f" in
      packages/*/*|libs/*/*) ;;
      *) continue ;;
    esac
    case "$f" in
      *.ts|*.tsx)
        pkg="$(printf '%s' "$f" | cut -d/ -f1-2)"
        [ "${pkg%%/*}" = libs ] && [ -z "$(git -C "$wt" ls-tree "$base" -- "$pkg/tsconfig.json" 2>/dev/null)" ] && pkg="$(printf '%s' "$f" | cut -d/ -f1-3)"
        cfg="$(git -C "$wt" show "$base:$pkg/tsconfig.json" 2>/dev/null || true)"
        if printf '%s' "$cfg" | grep -Eq '"(strict|noImplicitAny)"[[:space:]]*:[[:space:]]*false'; then n_loose=$((n_loose+1)); else n_strict=$((n_strict+1)); fi ;;
      *.js|*.jsx|*.mjs|*.cjs) n_loose=$((n_loose+1)) ;;
    esac
  done
  if [ $n_strict -gt 0 ] && [ $n_loose -gt 0 ]; then echo mixed
  elif [ $n_strict -gt 0 ]; then echo strict
  elif [ $n_loose -gt 0 ]; then echo loose
  fi
}

# telemetry_record <KEY>
#   Append one run to the event log. The log is append-only, one line per run,
#   so a relaunched ticket keeps both attempts. The rollup is derived from it.
# _telemetry_proxy_cost <key> <from epoch> <to epoch>   What the LLM proxy logged for this
# run, subagents included: {"usd": n, "models": {model: usd}}. Nothing when the store has
# no calls for it (no proxy then, or a run before it). The proxy names a pipeline run by
# its ticket in lower case, and a ticket can have several runs, so the window matters.
_telemetry_proxy_cost() {
  declare -F db_on >/dev/null && db_on || return 0
  [[ "$2" =~ ^[0-9]+$ && "$3" =~ ^[0-9]+$ ]] || return 0
  local run; run="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  db_json "SELECT model, sum(usd) AS usd FROM llm_calls WHERE run = $(db_q "$run")
      AND at >= strftime('%Y-%m-%dT%H:%M:%SZ', $2, 'unixepoch') AND at <= strftime('%Y-%m-%dT%H:%M:%SZ', $3, 'unixepoch')
      GROUP BY model;" \
    | jq -c 'select(length > 0) | {usd: (map(.usd) | add * 100 | round / 100), models: (map({key: .model, value: (.usd * 100 | round / 100)}) | from_entries)}'
}

# _telemetry_keep_transcript <KEY> <slot> <launched_at>   Keep each run's transcript 30 days, as a Slack
# session's is: the slot holds only its last run's. Best effort: a failure never fails the record.
_telemetry_keep_transcript() {
  local f="${2:+$2/.fxa-auto-session.jsonl}" d="${PIPE_STATE_DIR:-}/transcripts" ts t
  [ -n "${PIPE_STATE_DIR:-}" ] && [ -n "$f" ] && [ -s "$f" ] && mkdir -p "$d" 2>/dev/null || return 0
  [ "${3:-0}" != 0 ] && ts="$3" || ts="$(date +%s)"
  ts="$(date -u -d "@$ts" +%Y%m%dT%H%M%SZ 2>/dev/null || date -u -r "$ts" +%Y%m%dT%H%M%SZ)" || return 0
  t="$(mktemp "${d}/.keep.XXXXXX")" || return 0
  { tar -czf "$t" -C "$2" .fxa-auto-session.jsonl 2>/dev/null && mv -f "$t" "${d}/${1}-${ts}.claude.tgz"; } || rm -f "$t"
  find "$d" -name '*.claude.tgz' -mtime +30 -exec rm -f {} + 2>/dev/null || true
}

telemetry_record() {
  pipeline_require || return 1
  local key="${1:-}"; [ -n "$key" ] || { echo "ERROR: record needs <KEY>" >&2; return 1; }
  local wt; wt="$(_telemetry_worktree_for_key "$key")" || {
    echo "WARN: no pool worktree is on $(worktree_branch_for "$key"); commit and files_changed will be empty." >&2
    wt=""
  }
  local log; log="$(pipeline_launch_log "$key")"
  # The launch log's birth time is the run's identity: the launcher deletes the
  # log before every launch, so no two runs of a key share it. Recording is
  # idempotent on (issue, launched_at), which lets `launch` record the run a
  # slot still holds and lets `done` record it again without a second row.
  local launched_at=0 strict=""
  [ -f "$log" ] && launched_at="$(pipeline_launch_started "$log" 2>/dev/null || echo 0)"
  if [ "$launched_at" != "0" ] && [ -s "$PIPE_RUNS_FILE" ] \
     && jq -e --arg k "$key" --argjson t "$launched_at" 'select(.issue == $k and .launched_at == $t)' "$PIPE_RUNS_FILE" >/dev/null 2>&1; then
    echo "already recorded $key (launched_at $launched_at)"; return 0
  fi
  local usage secs pr sha files base
  # A failed read already printed an error document; `|| echo` inside the
  # substitution made it two, which beat the zero check and wrote two rows.
  usage="$(telemetry_usage "$key" 2>/dev/null)" || usage='{}'
  # No transcript means no run. A zero row would show as a phantom run in the merge summary.
  if [ "$(printf '%s\n' "$usage" | jq -r '((.input//0)+(.output//0)+(.cache_read//0)+(.cache_write//0))')" = "0" ]; then
    echo "WARN: no transcript found for $key; nothing recorded." >&2; return 1
  fi
  # A relaunch reads the same transcript as the run it resumes, under a new
  # launch time, and each relaunch attempt recorded that run again. The same
  # token counts for the same ticket are the same run.
  if [ -s "$PIPE_RUNS_FILE" ] && jq -e --arg k "$key" --argjson u "$usage" \
       'select(.issue == $k and .input == $u.input and .output == $u.output and .cache_read == $u.cache_read
               and .cache_write == $u.cache_write and .messages == $u.messages)' "$PIPE_RUNS_FILE" >/dev/null 2>&1; then
    echo "already recorded $key (the same run, relaunched)"; return 0
  fi
  # The launch log's lifespan, not "now minus launch": `record` can run days
  # after the agent stopped. The launcher deletes the log before each launch, so
  # its birth time is the start. End at the handoff file when present, because
  # the launcher keeps writing the log while it polls CI.
  local done_file="${wt:+${wt}/.fxa-auto-done.json}"
  secs="$( [ -f "$log" ] && python3 -c "
import os,sys
s=os.stat(sys.argv[1]); end=s.st_mtime
# Linux has no birth time: the launch time the launcher wrote is the same moment.
start=getattr(s,'st_birthtime',None) or float(sys.argv[3])
d=sys.argv[2]
if d and os.path.exists(d):
    m=os.stat(d).st_mtime
    if m>start: end=m
print(max(0,int(end-start)) if start else 0)" "$log" "${done_file:-}" "$launched_at" || echo 0 )"
  pr="$( { grep -o 'https://github.com/[^ ]*/pull/[0-9]*' "$log" 2>/dev/null || true; } | tail -1)"
  local kind; kind="$( { grep -m1 -o 'Run kind: [a-z-]*' "$log" 2>/dev/null || true; } | awk '{print $3}')"; kind="${kind:-fix}"
  if [ -n "$wt" ]; then
    base="origin/${FXA_WORKTREE_BASE}"
    sha="$(git -C "$wt" rev-parse --short HEAD 2>/dev/null || echo '')"
    files="$(git -C "$wt" diff --name-only "${base}...HEAD" 2>/dev/null | wc -l | tr -d ' ')"
    strict="$(git -C "$wt" diff --name-only "${base}...HEAD" 2>/dev/null | _telemetry_strictness "$wt" "$base")"
  else
    sha=""; files=0; strict=""
  fi

  # Price this run from its own model, then store the rate alongside it so an
  # old row stays interpretable after list prices move.
  local model rates cost
  model="$(printf '%s\n' "$usage" | jq -r '.model // ""')"
  rates="$(_telemetry_price_for "$model")"
  # A run with a per-model breakdown (subagents on a cheaper model) is priced
  # model by model; the single-rate path below is the fallback for old rows.
  if [ "$(printf '%s\n' "$usage" | jq -r '.models // empty | length')" != "" ]; then
    local m table="" mr
    for m in $(printf '%s\n' "$usage" | jq -r '.models | keys[]'); do
      mr="$(_telemetry_price_for "$m")"; [ -n "$mr" ] || { echo "WARN: no price row for model '$m'" >&2; continue; }
      table="${table}${m} ${mr}\n"
    done
    cost="$(printf '%s\n' "$usage" | jq -c --arg t "$(printf "$table")" '
      ($t | split("\n") | map(select(length>0) | split(" ") | {key:.[0], value:(.[1:]|map(tonumber))}) | from_entries) as $p
      | { cost_usd: ([.models | to_entries[] | select($p[.key] != null) |
            # The 1-hour count is at most the whole write count, as the proxy clamps it.
            ([.value.cache_write_1h//0, .value.cache_write] | min) as $h
            | (.value.input*$p[.key][0] + .value.output*$p[.key][1] + (.value.cache_write - $h)*$p[.key][2]
             + $h*2*$p[.key][0] + .value.cache_read*$p[.key][3]) / 1000000]
            | add // 0 | . * 100 | round / 100),
          priced: ($p | with_entries(.value |= {input:.[0], output:.[1], cache_write:.[2], cache_read:.[3]})) }')"
  elif [ -n "$rates" ]; then
    cost="$(printf '%s\n' "$usage" | jq -c --arg r "$rates" '
      ($r | split(" ") | map(select(length>0) | tonumber)) as $p
      | ([.cache_write_1h//0, .cache_write//0] | min) as $h
      | { cost_usd: (((.input//0)*$p[0] + (.output//0)*$p[1]
                    + ((.cache_write//0) - $h)*$p[2] + $h*2*$p[0] + (.cache_read//0)*$p[3]) / 1000000
                    * 100 | round / 100),
          priced: {input:$p[0], output:$p[1], cache_write:$p[2], cache_read:$p[3]} }')"
  else
    # Say so at record time. An unpriced row is silent in the rollup, so the
    # total reads low and nobody knows why until someone counts the rows.
    echo "WARN: no price row for model '${model:-<none>}'; this run is recorded unpriced and the rollup understates spend." >&2
    cost='{"cost_usd":null,"priced":null}'
  fi

  # The transcript holds only the main agent: its subagents (the wrap-up steps) were
  # about half the real cost. The proxy logs every call, so its total wins when it has
  # this run; the transcript's price stays beside it. 2 minutes of slack for the last call.
  local proxy="" to
  to=$(( launched_at + ${secs:-0} + 120 )); [ "${secs:-0}" -gt 0 ] || to="$(date +%s)"
  [ "$launched_at" != "0" ] && proxy="$(_telemetry_proxy_cost "$key" "$launched_at" "$to" 2>/dev/null || true)"
  if [ -n "$proxy" ]; then
    cost="$(printf '%s\n' "$cost" | jq -c --argjson p "$proxy" '. + {transcript_cost_usd: .cost_usd, cost_usd: $p.usd, cost_models: $p.models, cost_source: "proxy"}')"
  else
    cost="$(printf '%s\n' "$cost" | jq -c '. + {cost_source: "transcript"}')"
  fi

  # Which credential paid for this run. A subscription token is not metered per
  # token, so blending the two makes cost per ticket meaningless.
  local billing="api"
  case "${CLAUDE_CODE_OAUTH_TOKEN:-}" in sk-ant-oat*) billing="subscription" ;; esac

  mkdir -p "$(dirname "$PIPE_RUNS_FILE")"
  local row; row="$(printf '%s\n' "$usage" | jq -c --arg k "$key" --arg pr "$pr" --arg sha "$sha" \
      --argjson secs "${secs:-0}" --argjson files "${files:-0}" --arg at "$(date -u +%FT%TZ)" --arg strict "$strict" \
      --argjson cost "$cost" --arg billing "$billing" --arg kind "$kind" --argjson launched "$launched_at" \
      '. + $cost + {issue:$k, kind:$kind, pr:$pr, commit:$sha, files_changed:$files, strict:$strict, wall_seconds:$secs, launched_at:$launched, recorded_at:$at, billing:$billing}')" || return 1
  printf '%s\n' "$row" >>"$PIPE_RUNS_FILE"
  declare -F db_ingest >/dev/null && db_ingest runs "$row"
  _telemetry_keep_transcript "$key" "$wt" "$launched_at"
  echo "recorded $key -> $PIPE_RUNS_FILE"
  tail -1 "$PIPE_RUNS_FILE"
  telemetry_costs >/dev/null && echo "rolled up -> $PIPE_COSTS_FILE"
}

# telemetry_reprice   Price the runs recorded before proxy pricing (no cost_source) from
# the proxy, where it logged them. In place, with a backup, under the pipeline lock: the
# rollup and the store are rebuilt from this file, so an added row would count twice.
# A run outside the proxy's records keeps its transcript price. Safe to run again.
telemetry_reprice() {
  pipeline_lock || return 1
  local tmp n=0 line p a e
  cp "$PIPE_RUNS_FILE" "${PIPE_RUNS_FILE}.bak-$(date -u +%Y%m%d%H%M%S)"
  tmp="$(mktemp "${PIPE_RUNS_FILE}.XXXXXX")"
  while IFS= read -r line; do
    p=""
    if [ -n "$line" ] && [ -z "$(jq -r '.cost_source // empty' <<< "$line" 2>/dev/null)" ]; then
      a="$(jq -r '.launched_at // 0' <<< "$line")"
      e="$(_epoch_of "$(jq -r '.recorded_at // ""' <<< "$line")" 2>/dev/null || echo 0)"
      [ "$a" != 0 ] && [ "${e:-0}" -gt "$a" ] && p="$(_telemetry_proxy_cost "$(jq -r '.issue' <<< "$line")" "$a" "$e" 2>/dev/null || true)"
    fi
    if [ -n "$p" ]; then
      jq -c --argjson p "$p" '. + {transcript_cost_usd: .cost_usd, cost_usd: $p.usd, cost_models: $p.models, cost_source: "proxy"}' <<< "$line"; n=$((n + 1))
    else printf '%s\n' "$line"; fi
  done < "$PIPE_RUNS_FILE" > "$tmp"
  chmod --reference="$PIPE_RUNS_FILE" "$tmp" 2>/dev/null || chmod 644 "$tmp"
  mv "$tmp" "$PIPE_RUNS_FILE"
  declare -F db_import >/dev/null && db_import >/dev/null
  telemetry_costs >/dev/null
  pipeline_unlock
  echo "repriced $n runs from the proxy; the old file is beside it as ${PIPE_RUNS_FILE##*/}.bak-*"
}

# Roll the event log up into a per-issue view. Rebuilt from scratch each time,
# so it can never drift from the event log.
telemetry_costs() {
  pipeline_require || return 1
  [ -f "$PIPE_RUNS_FILE" ] || { echo "ERROR: no run log at $PIPE_RUNS_FILE" >&2; return 1; }
  mkdir -p "$(dirname "$PIPE_COSTS_FILE")"
  jq -s 'group_by(.issue) | map({
      key: .[0].issue,
      value: {
        runs: length,
        cost_usd: (map(.cost_usd // 0) | add | .*100 | round / 100),
        unpriced_runs: (map(select(.cost_usd == null)) | length),
        billing: (map(.billing) | unique - [null] | join(",")),
        model: (map(.model) | unique - [null] | join(",")),
        pr: (map(.pr) | map(select(. != null and . != "")) | last // ""),
        commit: (map(.commit) | map(select(. != null and . != "")) | last // ""),
        files_changed: (map(.files_changed // 0) | max),
        wall_seconds: (map(.wall_seconds // 0) | add),
        tokens: {
          input:       (map(.input // 0)       | add),
          output:      (map(.output // 0)      | add),
          cache_write: (map(.cache_write // 0) | add),
          cache_read:  (map(.cache_read // 0)  | add)
        },
        last_recorded: (map(.recorded_at) | max)
      }
    }) | from_entries' "$PIPE_RUNS_FILE" >"${PIPE_COSTS_FILE}.tmp" \
    && mv "${PIPE_COSTS_FILE}.tmp" "$PIPE_COSTS_FILE"
  echo "$PIPE_COSTS_FILE"
}

# telemetry_merge_comment <KEY>
#   Render the comment posted when a ticket is labelled merged: what landed,
#   how long the agent runs took, which models, and the API-list-price estimate
#   (the dashboard keeps the token counts). Rows come from the run log; a ticket with no rows
#   gets a one-line comment rather than invented numbers. Deliberately says
#   nothing about how the runs were billed. PIPE_MERGE_USAGE=0 (jira.usage: false) leaves only the head.
telemetry_merge_comment() {
  pipeline_require || return 1
  local key="${1:-}" pr="${2:-}"
  [ "${PIPE_MERGE_USAGE:-1}" != 0 ] || { printf '::success\n**Merged**%s\n' "${pr:+ · [PR #${pr##*/}](${pr})}"; return 0; }
  # Count launches from the ledger, not the run log, so an unrecorded run still
  # shows as a launch without numbers.
  local launches=0
  [ -f "${PIPE_STATE_DIR}/launches.log" ] && launches="$(awk -v k="$key" '$2==k' "${PIPE_STATE_DIR}/launches.log" | wc -l | tr -d ' ')"
  [ -s "$PIPE_RUNS_FILE" ] || { printf '::success\n**Merged**%s\n- Agent launches: %s\n- No run telemetry was recorded for this ticket.\n' "${pr:+ · [PR #${pr##*/}](${pr})}" "$launches"; return 0; }
  jq -r -s --arg k "$key" --arg pr "$pr" --argjson launches "$launches" '
    def mins: (. / 60 | round) as $m | if $m >= 60 then "\($m/60|floor)h \($m%60)m" else "\($m)m" end;
    def head($u): "::success\n**Merged**\(if $u != "" and $u != null then " · [PR #\($u | split("/") | last)](\($u))" else "" end)";
    def usd: "$" + ((. * 100 | round / 100) | tostring);
    def n: tostring | gsub("(?<a>\\d)(?=(?:\\d{3})+$)"; "\(.a),");
    def short: if . >= 1000000 then "\(. / 100000 | round / 10)M" elif . >= 1000 then "\(. / 1000 | round)k" else tostring end;
    def count($w; $ws): if . == 1 then "1 \($w)" else "\(.) \($ws)" end;
    [.[] | select(.issue == $k)] | sort_by(.recorded_at) as $r
    | if ($r|length) == 0 then "\(head($pr))\n- Agent launches: \($launches)\n- No run telemetry was recorded for this ticket."
      else
        ($r | map(.wall_seconds//0) | add) as $wall
        | ($r | map(.cost_usd//0) | add) as $cost
        | ($r | map(.models // {(.model//"unknown"): {}} | keys[]) | unique | map(select(. != "<synthetic>"))) as $models
        | (if $pr != "" then $pr else ($r|map(.pr)|map(select(. != "" and . != null))|last) end) as $url
        | ($r | map(select(.cost_usd == null)) | length) as $np
        | ($r | map(select(.source == "assistant-sum")) | length) as $approx
        | ($r | group_by(.kind // "fix") | map({k: (.[0].kind // "fix"), n: length}) | sort_by({fix: 0, feedback: 1, rebase: 2}[.k] // 3)) as $kinds
        | [ head($url),
            "- Agent time: \($wall|mins) in \($r|length | count("run"; "runs"))\(if ($r|length) > 1 then ": " + ([$kinds[] | if .k == "fix" then (.n|count("fix"; "fixes")) elif .k == "feedback" then (.n|count("review round"; "review rounds")) elif .k == "rebase" then (.n|count("rebase"; "rebases")) else "\(.n) \(.k)" end] | join(", ")) else "" end)\(if $launches > ($r|length) then " (\($launches) launched, \($r|length) recorded)" else "" end)",
            "- Tokens: in \($r|map(.input//0)|add|n), out \($r|map(.output//0)|add|n), cache write \($r|map(.cache_write//0)|add|short), cache read \($r|map(.cache_read//0)|add|short)",
            "- Cost: \(if $np == ($r|length) then "no price recorded" else "\($cost|usd) at Anthropic list prices\(if $np > 0 then ", with no price for \($np) of the runs" else "" end)" end). Models: \($models|join(", "))",
            "- The rate that Mozilla pays can be lower.\(if $approx > 0 then " The real cost can be higher: the stream log does not count all output tokens for \($approx) of the runs." else "" end)" ]
        | join("\n")
      end' "$PIPE_RUNS_FILE"
}
