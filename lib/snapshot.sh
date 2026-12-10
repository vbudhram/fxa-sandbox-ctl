#!/bin/bash
# snapshot.sh: the whole pipeline state as one JSON document, for the dashboard.
# Every field comes from the functions the pass uses, so the page cannot disagree
# with the pipeline.

[ -n "${_FXA_SNAPSHOT_LOADED:-}" ] && return 0
_FXA_SNAPSHOT_LOADED=1

# Pool slots with the branch each holds and the agent running on it, as JSON.
_snapshot_pool() {
  local root parent slot path branch agent
  root="$(worktree_repo_root)" || return 1
  parent="$(dirname "$root")"
  while IFS= read -r slot; do
    [ -z "$slot" ] && continue
    path="${parent}/${slot}"
    branch="$(git -C "$path" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '')"
    agent="$(_worktree_agent_for_workspace "$path")"
    printf '%s\t%s\t%s\n' "$slot" "$branch" "$agent"
  done <<< "$(worktree_pool_slot_names)" \
  | jq -R -s 'split("\n") | map(select(length > 0) | split("\t"))
      | map({ slot: .[0],
              branch: (if (.[1] // "") == "" then null else .[1] end),
              key:    (if (.[1] // "") == "" then null else (.[1] | ascii_upcase) end),
              agent:  (if (.[2] // "") == "" then null else .[2] end),
              busy:   ((.[2] // "") != "") })'
}

# Recorded admission skips. The reason is free text and holds spaces, so split
# on the first three fields only.
# _snapshot_last_pass   The last passes.jsonl row as JSON, or null when there is none or it does not parse.
_snapshot_last_pass() {
  tail -n 1 "${PIPE_STATE_DIR}/passes.jsonl" 2>/dev/null | jq -c . 2>/dev/null | grep . || echo null
}

# _snapshot_facts <key...>   For the listed keys only: why each is blocked, when it was first queued and
# its skip kind, from <KEY>.blocked-why, <KEY>.queued-at and field 5 of <KEY>.skipped, in one awk and
# one jq, so hundreds of stale state files cost nothing. Prints {KEY: {why, queued_at, skip_kind}}.
_snapshot_facts() {
  local k e files=()
  for k in "$@"; do for e in blocked-why queued-at skipped; do [ -f "${PIPE_STATE_DIR}/${k}.${e}" ] && files+=("${PIPE_STATE_DIR}/${k}.${e}"); done; done
  [ ${#files[@]} -gt 0 ] || { echo '{}'; return 0; }
  # A file the pass removes meanwhile gives no row, not a failed snapshot (awk exits 2 on it).
  { awk -F'\t' 'FNR == 1 { n = split(FILENAME, p, "/"); f = p[n]; i = index(f, "."); k = substr(f, 1, i - 1); e = substr(f, i + 1)
      if (e == "blocked-why") print k "\twhy\t" $1 "\t" $2 "\t" $3
      else if (e == "queued-at") print k "\tq\t" $1
      else if (e == "skipped") print k "\tskip\t" $5 }' "${files[@]}" 2>/dev/null || true; } \
  | jq -R -s 'split("\n") | map(select(length > 0) | split("\t")) | reduce .[] as $r ({};
      if $r[1] == "why" then .[$r[0]].why = (if ($r[2] | test("^[0-9]+$")) and (($r[3] // "") != "")
                                            then {kind: $r[3], text: ($r[4] // ""), at: ($r[2] | tonumber)} else null end)
      elif $r[1] == "q" then .[$r[0]].queued_at = ($r[2] | tonumber? // null)
      else .[$r[0]].skip_kind = (if ($r[2] // "") == "" then null else $r[2] end) end)'
}

_snapshot_skipped() {
  # The ticket each hold waits on (pipeline_hold), by key.
  local f held='{}'
  for f in "${PIPE_STATE_DIR}"/*.held; do
    [ -f "$f" ] && held="$(jq -c --arg k "$(basename "$f" .held)" --arg b "$(head -1 "$f")" '. + {($k): $b}' <<< "$held")"
  done
  pipeline_skipped 2>/dev/null \
  | jq -R -s --argjson held "$held" 'split("\n") | map(select(length > 0)
      | capture("^(?<key>[^ ]+) (?<passes>[0-9]+) (?<last>[^ ]+) (?<reason>.*)$"))
      | map(.passes |= tonumber | .held_by = ($held[.key] // null))'
}

# Per-ticket detail for the runs in flight. One SSH per live VM, so the pool size bounds it.
_snapshot_inflight() {
  local keys="${1:-}"
  [ -n "$keys" ] || { echo '[]'; return 0; }
  local key branch stage vm alive log started now wt files commits stat_line
  local cfiles cstat handoff attempts agent
  now="$(date +%s)"
  for key in $keys; do
    branch="$(worktree_branch_for "$key")"
    if vm_is_running "$branch" 2>/dev/null; then
      vm=true
      if agent_alive "$branch" 2>/dev/null; then alive=true; else alive=false; fi
    else
      vm=false; alive=false
    fi
    # progress prints "KEY stage [detail]"; keep the stage and the detail apart.
    stage="$(pipeline_progress "$key" 2>/dev/null | cut -d' ' -f2- || echo 'unknown')"
    # The launch log is created at launch, so its birth time is the run's start.
    log="$(pipeline_launch_log "$key")"
    started="$( [ -f "$log" ] && pipeline_launch_started "$log" 2>/dev/null || echo '' )"
    # Progress is changed files and commits: the launcher's elapsed counter freezes
    # (macOS block-buffers its stdout). Carry the committed range too, since the
    # dirty tree drops to zero once the host commits.
    wt="$(_telemetry_worktree_for_key "$key" 2>/dev/null || echo '')"
    if [ -n "$wt" ]; then
      # gce: the tree and the transcript are on the runner until pulled.
      _worktree_pull_if_remote "$wt"
      # grep -c prints 0 and fails on no match: `|| echo 0` would add a second
      # line, which split into a phantom row with key "0".
      files="$(git -C "$wt" status --porcelain 2>/dev/null \
               | grep -vcE '^\?\? (\.fxa-|packages/fxa-auth-server/config/newKey\.json)' \
               || true)"
      files="$(printf '%s' "$files" | head -1 | tr -dc '0-9')"
      commits="$(git -C "$wt" log --oneline "origin/${FXA_WORKTREE_BASE}..HEAD" 2>/dev/null | wc -l | tr -d ' ')"
      stat_line="$(git -C "$wt" diff --shortstat 2>/dev/null | tr -d '\n')"
      if [ "${commits:-0}" -gt 0 ]; then
        cfiles="$(git -C "$wt" diff --name-only "origin/${FXA_WORKTREE_BASE}...HEAD" 2>/dev/null | wc -l | tr -d ' ')"
        cstat="$(git -C "$wt" diff --shortstat "origin/${FXA_WORKTREE_BASE}...HEAD" 2>/dev/null | tr -d '\n')"
      else
        cfiles=0; cstat=""
      fi
      # Tells "agent still working" from "agent done, host has not pushed yet".
      [ -f "${wt}/.fxa-auto-done.json" ] && handoff=true || handoff=false
      agent="$(_snapshot_agent_json "${wt}/.fxa-auto-claude.jsonl" "$now")"
    else
      files=0; commits=0; stat_line=""; cfiles=0; cstat=""; handoff=false; agent=null
    fi
    attempts="$(cat "${PIPE_STATE_DIR}/${key}.attempts" 2>/dev/null | head -1 | tr -dc '0-9')"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$key" "$branch" "$vm" "$alive" \
      "$( [ -n "$started" ] && echo $(( now - started )) || echo '' )" "$stage" \
      "${files:-0}" "${commits:-0}" "$stat_line" \
      "${cfiles:-0}" "$cstat" "$handoff" "${attempts:-0}" "${agent:-null}"
  done \
  | jq -R -s 'split("\n") | map(select(length > 0) | split("\t"))
      | map({ key: .[0], branch: .[1],
              vm_running: (.[2] == "true"), agent_alive: (.[3] == "true"),
              elapsed_seconds: (if (.[4] // "") == "" then null else (.[4] | tonumber) end),
              stage: ((.[5] // "") | split(" ")[0]),
              detail: ((.[5] // "") | split(" ")[1:] | join(" ")),
              files_changed: ((.[6] // "0") | tonumber? // 0),
              commits: ((.[7] // "0") | tonumber? // 0),
              diffstat: (.[8] // ""),
              committed_files: ((.[9] // "0") | tonumber? // 0),
              committed_diffstat: (.[10] // ""),
              handoff: (.[11] == "true"),
              attempts: ((.[12] // "0") | tonumber? // 0),
              agent: ((.[13] // "null") | fromjson? // null) })'
}

# _snapshot_instances   Every VM the backend knows, owned or not: on gce a leaked
# instance keeps billing, and nothing else on the page shows it.
_snapshot_instances() {
  local line name state age where
  vm_list 2>/dev/null | while IFS= read -r line; do
    [ -n "$line" ] || continue
    where="${FXA_VM_BACKEND:-tart}"
    case "$where" in
      gce)  IFS=$'\t' read -r name state age where <<< "$line"; where="${where:-gce}" ;;
      *)    name="$(printf '%s' "$line" | awk '{print $2}')"; state="$(printf '%s' "$line" | awk '{print $NF}')"; age="" ;;
    esac
    printf '%s\t%s\t%s\t%s\n' "$name" "$state" "$age" "$where"
  done | jq -R -s --argjson max "${PIPE_RUN_SECONDS:-${FXA_GCE_MAX_RUN_SECONDS:-5400}}" 'split("\n") | map(select(length > 0) | split("\t"))
      | map({ name: .[0], state: (.[1] // "" | ascii_downcase),
              age_seconds: (if (.[2] // "") == "" then null else (.[2] | tonumber) end),
              max_seconds: $max, where: (.[3] // null) })'
}

# _snapshot_agent_json <jsonl> <now>   What the agent is doing, from its transcript.
# tee also catches stray stderr lines, so fromjson? drops what is not JSON.
# idle_seconds uses the file's mtime, which moves on every event. cost_usd and
# is_error come only with the result event; cost_so_far shows spend mid-run.
_snapshot_agent_json() {
  local f="$1" now="$2" mtime model rates
  [ -s "$f" ] || { echo null; return 0; }
  mtime="$(_mtime "$f" 2>/dev/null || echo "$now")"
  # rsync -a keeps the runner's mtime and its clock can run ahead of ours.
  [ "$mtime" -gt "$now" ] && mtime="$now"
  # The first assistant event ("Goal set") reports model <synthetic>; skip it.
  model="$(jq -R -r 'fromjson? | select(.type=="assistant") | .message.model // empty | select(startswith("<") | not)' "$f" 2>/dev/null | head -1)"
  rates="$(_telemetry_price_for "$model")"
  [ -n "$rates" ] || rates="0 0 0 0"
  jq -R -s -c --argjson idle "$(( now - mtime ))" --arg model "$model" \
     --argjson p "$(printf '%s' "$rates" | awk '{printf "[%s,%s,%s,%s]",$1,$2,$3,$4}')" '
    split("\n") | map(fromjson?) |
    (map(select(.type=="assistant"))) as $a |
    ($a | map(.message.content[]? | select(.type=="text") | .text) | last // "") as $text |
    ($a | map(.message.content[]? | select(.type=="tool_use")
              | .name + " " + ((.input.command // .input.file_path // .input.pattern // .input.description // "") | tostring)) | last // "") as $tool |
    (map(select(.type=="result")) | last) as $r |
    # Claude Code writes one line per content block, each repeating its message'"'"'s
    # usage: count each message once, by its id.
    ((($a | map(select(.message.id != null)) | group_by(.message.id) | map(last)) + ($a | map(select(.message.id == null))))
      | map(.message.usage // {}) |
      { in: (map(.input_tokens // 0) | add // 0), out: (map(.output_tokens // 0) | add // 0),
        cache_read: (map(.cache_read_input_tokens // 0) | add // 0),
        cache_write: (map(.cache_creation_input_tokens // 0) | add // 0),
        cache_write_1h: (map(.cache_creation.ephemeral_1h_input_tokens // 0) | add // 0) }) as $u0 |
      # The 1-hour count is at most the write count, as the proxy and telemetry_record clamp it.
      ($u0 + {cache_write_1h: ([$u0.cache_write_1h, $u0.cache_write] | min)}) as $u |
    { turns: ($a | length), idle_seconds: $idle, model: $model, tokens: $u,
      # A 1-hour cache write costs 2x input, the rest 5-minute writes at the cache_write rate (as the proxy prices them).
      cost_so_far: ((($u.in * $p[0] + $u.out * $p[1] + ($u.cache_write - $u.cache_write_1h) * $p[2] + $u.cache_write_1h * 2 * $p[0] + $u.cache_read * $p[3]) / 1000000 * 100 | round) / 100),
      last_text: ($text | split("\n") | map(select(test("\\S"))) | first // "" | gsub("\\s+"; " ") | .[0:200]),
      last_tool: ($tool | gsub("\\s+"; " ") | .[0:160]),
      cost_usd: ($r.total_cost_usd // null),
      is_error: (if $r then $r.is_error else null end),
      num_turns: ($r.num_turns // null) } as $out |
    # Codex events carry no model or price; tokens come from turn.completed.
    (map(select(.type=="item.completed") | .item)) as $cx |
    if ($a | length) > 0 or ($cx | length) == 0 then $out else
      (map(select(.type=="turn.completed") | .usage // {})) as $cu |
      $out + { turns: ($cu | length),
        tokens: { in: ($cu | map(.input_tokens // 0) | add // 0), out: ($cu | map(.output_tokens // 0) | add // 0),
                  cache_read: ($cu | map(.cached_input_tokens // 0) | add // 0), cache_write: 0 },
        last_text: ($cx | map(select(.type=="agent_message") | .text) | last // "" | split("\n") | map(select(test("\\S"))) | first // "" | gsub("\\s+"; " ") | .[0:200]),
        last_tool: ($cx | map(select(.type=="command_execution") | .command | sub("^/bin/bash -lc \u0027(?<c>.*)\u0027$"; "\(.c)")) | last // "" | gsub("\\s+"; " ") | .[0:160]) }
    end' "$f" 2>/dev/null || echo null
}

# One pipeline run and one pass or triage job as a Stats row: for this pipeline and for each other team's.
_STATS_RUN_ROW='def runrow: { at: .recorded_at, src: "pipeline", key: .issue, kind: (.kind // "not recorded"),
  usd: (.cost_usd // 0 | . * 100 | round / 100), min: (if (.wall_seconds // 0) > 0 then (.wall_seconds / 60 | round) else null end), model: (.model // "" | if . == "<synthetic>" then "" else sub("\\[1m\\]$"; "") end),
  models: (.cost_models // null), main_only: ((.cost_source // "") != "proxy"), pr: ((.pr // "") != ""),
  prn: ([.pr // "" | strings | capture("/pull/(?<n>[0-9]+)$") | .n | tonumber] | first // null),
  prr: ([.pr // "" | strings | capture("github.com/(?<r>[^/]+/[^/]+)/pull/") | .r] | first // null),
  end: (if (.launched_at // 0) > 0 and (.wall_seconds // 0) > 0 then (.launched_at + .wall_seconds | floor) else (.recorded_at // "" | try fromdateiso8601 catch null) end) };'
_STATS_JOB_ROW='def jobrow($llm): { at, src: "pass", key: .job, kind: .job, usd: (($llm.runs[.run // ""] // .cost_usd // 0) * 100 | round / 100),
  min: ((.duration_ms // 0) / 60000 | round), model: ((((.models // []) | map(select(test("haiku") | not)) | first) // (.models // [])[0]) // "" | sub("\\[1m\\]$"; "")), pr: false };'

# snapshot_stats_json   Run-log totals for the Stats page: weekly runs and
# spend, three ranges of whole Monday weeks, run kinds, costliest tickets and
# models. Cost is the log's token-based estimate; billing is left out.
snapshot_stats_json() {
  pipeline_require || return 1
  [ -s "$PIPE_RUNS_FILE" ] || { echo 'null'; return 0; }
  jq -s -c "$_STATS_RUN_ROW"'
    def med: sort | if length == 0 then null else .[length / 2 | floor] end;
    # A run with no recorded length (0: Linux runs before 3d4e006) is left out, not counted as 0.
    def mins: map(.wall_seconds // 0 | select(. > 0)) | med | if . == null then null else . / 60 | round end;
    def r2: . * 100 | round / 100;
    def wk: (.recorded_at[0:10] | strptime("%Y-%m-%d") | mktime) as $t | $t - ((($t / 86400 | floor) + 3) % 7) * 86400;
    map(. + {wk: wk}) as $all |
    ($all | map(.wk) | unique) as $weeks |
    def summary($r): {
      runs: ($r | length), tickets: ($r | map(.issue) | unique | length),
      spend: ($r | map(.cost_usd // 0) | add // 0 | r2),
      median_min: ($r | mins),
      per_ticket: ($r | group_by(.issue) | map(map(.cost_usd // 0) | add) | med | if . == null then null else r2 end),
      max_runs: ($r | group_by(.issue) | map(length) | max),
      from: ($r | map(.wk) | min | strftime("%b %-d")), to: ($r | map(.recorded_at) | max | .[0:10]) };
    {
      # One row per run, for the page to filter by date, source, kind and model.
      # The split by model when the proxy priced the run; else the main agent only (no subagents).
      rows: ($all | map(runrow)),
      weeks: ($all | group_by(.wk) | map({ start: (.[0].wk | strftime("%Y-%m-%d")), label: (.[0].wk | strftime("%b %-d")),
                                           runs: length, spend: (map(.cost_usd // 0) | add | r2) })),
      ranges: {
        all: summary($all),
        w5: summary($all | map(select(.wk >= ($weeks[-5] // $weeks[0])))),
        w2: summary($all | map(select(.wk >= ($weeks[-2] // $weeks[0]))))
      },
      kinds: ($all | group_by(.kind // "") | map({ kind: (.[0].kind // "not recorded"), runs: length,
               avg: (map(.cost_usd // 0) | add / length | r2), median_min: mins }) | sort_by(-.runs)),
      top: ($all | group_by(.issue) | map({ issue: .[0].issue, cost: (map(.cost_usd // 0) | add | r2), runs: length }) | sort_by(-.cost) | .[0:5]),
      models: ($all | map(.model // "") | map(select(. != "" and (startswith("<") | not))) | group_by(.) | map({ model: .[0], runs: length }) | sort_by(-.runs)),
      tickets: ($all | group_by(.issue) | map({ key: .[0].issue, value: {
        runs: length, cost: (map(.cost_usd // 0) | add | r2), turns: (map(.messages // 0) | add),
        models: (map(.model // "") | map(select(. != "" and (startswith("<") | not))) | unique),
        kinds: (group_by(.kind // "not recorded") | map({ key: (.[0].kind // "not recorded"), value: length }) | from_entries),
        median_min: mins,
        files: (sort_by(.recorded_at) | last | .files_changed // null),
        last: (map(.recorded_at) | max) } }) | from_entries)
    }' "$PIPE_RUNS_FILE" | _stats_add_rounds | _stats_add_rows | _stats_add_teams | _stats_add_prs | _stats_add_pipeline | _stats_add_load | _stats_add_memory
}

# _stats_add_teams   Every row gets its team (profile). The other teams' pipeline runs and passes
# join the rows from their own state folders, and team_passes has each team's passes in 7 days.
_stats_add_teams() {
  local f p d in; in="$(mktemp)"; cat > "$in"
  for p in $(_stats_teams); do
    d="${HOME}/.claude/state/${p}"
    jq -c --arg p "$p" --slurpfile r <(cat "$d/agent-runs.jsonl" 2>/dev/null || true) --slurpfile j <(cat "$d/job-costs.jsonl" 2>/dev/null || true) \
      --slurpfile ps <(cat "$d/passes.jsonl" 2>/dev/null || true) "$_STATS_RUN_ROW$_STATS_JOB_ROW"'
      (.llm // {}) as $llm | .rows += ($r | map(runrow + {profile: $p})) + ($j | map(jobrow($llm) + {profile: $p}))
      | (now - 7 * 86400) as $c | ($ps | map(select((.at // 0) >= $c))) as $w
      | .team_passes[$p] = {passes: ($w | length), work: ($w | map(select(.work)) | length), last: ($ps | map(.at) | max)}' "$in" > "${in}.n" && mv "${in}.n" "$in"
  done
  jq -c --arg me "${PIPE_PROFILE:-fxa}" '.rows |= map(.profile //= $me)' "$in"; rm -f "$in"
}

# _stats_teams   The other teams with a state folder: the folder teams and the record teams.
_stats_teams() {
  local p="" d=""
  for p in $( { ls "${FXA_PROFILES_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/profiles}"; ls "${FXA_TEAMS_DIR:-${HOME}/.claude/state/teams}" 2>/dev/null | sed -n 's/\.json$//p'; } 2>/dev/null | sort -u); do
    d="${HOME}/.claude/state/${p}"
    [[ "$p" =~ ^[a-z0-9-]+$ ]] && [ "$p" != "${PIPE_PROFILE:-fxa}" ] && [ -d "$d" ] && [ "$d" != "$PIPE_STATE_DIR" ] || continue
    echo "$p"
  done
}

# _stats_add_memory   Team memory saves in the last 30 days by result, the learnings they
# added, sent to the inbox or dropped, and the last digest (lib/memory.sh _memory_log).
_stats_add_memory() {
  local f="${FXA_MEMORY_LOG:-$HOME/.claude/state/memory.jsonl}" m=null
  [ -s "$f" ] && m="$(jq -sc '(now - 30 * 86400) as $c | (map(select(.run != "digest"))) as $s | ($s | map(select((.at | fromdate? // 0) >= $c))) as $r
    | { saves: ($r | group_by(.result) | map({key: .[0].result, value: length}) | from_entries),
        added: ($r | map(.added) | add // 0), inbox: ($r | map(.inbox) | add // 0), dropped: ($r | map(.dropped) | add // 0),
        last_digest: (map(select(.run == "digest")) | last // null) }' "$f" 2>/dev/null || echo null)"
  jq -c --argjson m "${m:-null}" '.memory = $m'
}

# Slack sessions (not dry runs) and the passes themselves, as rows beside the
# pipeline's runs, so the page can show the whole spend.
_stats_add_rows() {
  local sess jobs f llm='{}' usage="${FXA_LLM_PROXY_DIR:-$HOME/.claude/state/llm-proxy}/usage.jsonl" test
  # Test runs: dev bot and dry-run sessions, dev answers and hand-run CLI asks (the bot's ids are
  # ask-<6 hex>). The rows leave them out, so the LLM totals below do too.
  test="$( { _session_records | jq -r 'select(.owner == "U-DRYRUN" or .env == "dev") | .key' 2>/dev/null
      [ ! -s "${PIPE_STATE_DIR}/answers.jsonl" ] || jq -r 'select(.env == "dev" or (.id | test("^ask-[0-9a-f]{6}$") | not)) | .id' "${PIPE_STATE_DIR}/answers.jsonl" 2>/dev/null || true
    } | grep -E '^[A-Za-z0-9._-]+$' | jq -R . | jq -sc . )" || test='[]'
  # The LLM proxy's per-call log is the one cost source where it has the run. gap_usd: cache
  # writes on calls more than 5 min after the run's previous call, when the prompt cache had expired.
  if declare -F db_on >/dev/null && db_on; then
    # Ids are checked above, so the list is safe inside the quotes.
    local keep="(run IS NULL OR run NOT IN (SELECT value FROM json_each('${test:-[]}')))"
    llm="$(db_json "SELECT json_object(
      'runs', (SELECT json_group_object(run, u) FROM (SELECT run, round(sum(usd), 2) AS u FROM llm_calls WHERE run IS NOT NULL GROUP BY run)),
      'run_models', (SELECT json_group_object(run, json(m)) FROM (SELECT run, json_group_object(model, u) AS m FROM
          (SELECT run, model, round(sum(usd), 2) AS u FROM llm_calls WHERE run IS NOT NULL AND model IS NOT NULL GROUP BY run, model) GROUP BY run)),
      'days', (SELECT json_group_array(json_object('day', day, 'usd', usd, 'calls', calls, 'cache_write_usd', cw)) FROM (SELECT * FROM
               (SELECT substr(at, 1, 10) AS day, round(sum(usd), 2) AS usd, count(*) AS calls, round(sum(coalesce(usd_cache_write, 0)), 2) AS cw
                FROM llm_calls WHERE $keep GROUP BY 1 ORDER BY 1 DESC LIMIT 30) ORDER BY day)),
      'hour_usd', (SELECT coalesce(round(sum(usd), 2), 0) FROM llm_calls WHERE $keep AND unixepoch(at) > unixepoch('now') - 3600),
      'gap_usd', (SELECT round(coalesce(sum(usd_cache_write), 0), 2) FROM (SELECT usd_cache_write, at, lag(at) OVER (PARTITION BY run ORDER BY at, id) AS prev
               FROM llm_calls WHERE run IS NOT NULL AND $keep) WHERE (unixepoch(at) - unixepoch(prev)) > 300),
      'models', (SELECT json_group_array(json_object('day', day, 'model', model, 'calls', calls, 'usd', usd, 'input', i, 'cache_read', cr, 'cache_write', cw, 'output', o))
               FROM (SELECT substr(at, 1, 10) AS day, coalesce(model, '') AS model, count(*) AS calls, round(sum(coalesce(usd, 0)), 2) AS usd,
                 sum(coalesce(input_tokens, 0)) AS i, sum(coalesce(cache_read_input_tokens, 0)) AS cr, sum(coalesce(cache_creation_input_tokens, 0)) AS cw,
                 sum(coalesce(output_tokens, 0)) AS o FROM llm_calls
                 WHERE $keep AND substr(at, 1, 10) IN (SELECT DISTINCT substr(at, 1, 10) FROM llm_calls ORDER BY 1 DESC LIMIT 14)
                 GROUP BY 1, 2 ORDER BY 1, 2))) AS llm;" | jq -c '.[0].llm | fromjson')" || llm='{}'
  else
  [ -s "$usage" ] && llm="$(jq -sc --argjson test "${test:-[]}" 'def r2: . * 100 | round / 100;
    map(select(.run == null or (.run as $r | $test | index($r) | not)))
    | { runs: (map(select(.run != null)) | group_by(.run) | map({key: .[0].run, value: (map(.usd) | add | r2)}) | from_entries),
      run_models: (map(select(.run != null and .model != null)) | group_by(.run) | map({key: .[0].run,
               value: (group_by(.model) | map({key: .[0].model, value: (map(.usd) | add | r2)}) | from_entries)}) | from_entries),
      days: (group_by(.at[0:10]) | map({day: .[0].at[0:10], usd: (map(.usd) | add | r2), calls: length,
               cache_write_usd: (map(.usd_cache_write // 0) | add | r2)}) | .[-30:]),
      hour_usd: (now as $n | map(select((.at[0:19] + "Z" | fromdate? // 0) > $n - 3600) | .usd // 0) | add // 0 | r2),
      gap_usd: (map(select(.run != null)) | group_by(.run) | map(sort_by(.at) | . as $c
               | [range(1; length) | select(($c[.].at | fromdate) - ($c[. - 1].at | fromdate) > 300) | $c[.].usd_cache_write // 0] | add // 0) | add // 0 | r2),
      models: ((map(.at[0:10]) | unique | .[-14:]) as $d | map(select(.at[0:10] as $x | $d | index($x)))
               | group_by([.at[0:10], (.model // "")]) | map({day: .[0].at[0:10], model: (.[0].model // ""), calls: length, usd: (map(.usd // 0) | add | r2),
                   input: (map(.input_tokens // 0) | add), cache_read: (map(.cache_read_input_tokens // 0) | add),
                   cache_write: (map(.cache_creation_input_tokens // 0) | add), output: (map(.output_tokens // 0) | add)})) }' \
    "$usage" 2>/dev/null || echo '{}')"
  fi
  # A session goes direct to the API, not through the proxy, and its cost prices every token at the
  # main model (_snapshot_agent_json), so its spend counts there, as the main agent only.
  # $llm goes in as a file: it passed 128 KB, the most one argument can hold, and every session row was lost.
  sess="$(_session_records | jq -sc --slurpfile L <(printf '%s' "$llm") --arg cm "${FXA_AGENT_MODEL:-claude-opus-5-5}" --arg xm "${FXA_CODEX_MODEL:-gpt-6-astra}" '
    $L[0] as $llm |
    def n: if . == null or . == "" then null else (tonumber? // null) end;
    # conv: the first session of a resume chain, so one Slack conversation counts once.
    (map({key: .key, value: (.resume_from // null)}) | from_entries) as $rf
    | def root($d): if $d < 50 and ($rf[.] // null) != null and $rf[.] != . then $rf[.] | root($d + 1) else . end;
    # A dependency fix (fix_pr) is its own source. Every viewer reads this feed, so its row has no PR or person.
    map(select(.owner != "U-DRYRUN" and .env != "dev") | ((.summary // "{}") | fromjson? // {}) as $s | ((.fix_pr // "" | tostring) != "") as $fx
      | { at: ((.created // 0) | floor | todate), src: (if $fx then "depfix" else "slack" end), key: .key, conv: (.key | root(0)), kind: "session", usd: ($llm.runs[.key] // $s.cost // 0),
          min: ($s.minutes // null), model: (if .runtime == "codex" then (.agent_model // $xm) else (.agent_model // $cm) | sub("\\[1m\\]$"; "") end), models: ($llm.run_models[.key] // null),
          main_only: ($llm.run_models[.key] == null), pr: (($fx | not) and (.pr_url // "") != ""), who: (if $fx then null else .owner_name // null end),
          prn: (if $fx then null else [.pr_url // "" | capture("/pull/(?<n>[0-9]+)$") | .n | tonumber] | first // null end),
          prr: (if $fx then null else [.pr_url // "" | capture("github.com/(?<r>[^/]+/[^/]+)/pull/") | .r] | first // null end),
          profile: (.profile // "fxa"),
          runner_s: (.runner_s | n), busy_s: (.busy_s | n), idle_s: (.idle_s | n), boot_s: (.boot_s | n),
          backend: (.boot_backend // null), stop: (.stop_reason // null), peak: ((.res_peak // "") | fromjson? // null),
          compute_usd: (.compute_usd | n), verify_runs: (.verify_runs | n), verify_full: (.verify_full | n), verify_s: (.verify_s | n),
          verify_fail_runs: (.verify_fail_runs | n), stack_starts: (.stack_starts | n), stack_s: (.stack_s | n), stack_fails: (.stack_fails | n),
          t0: (.created | n | if . then floor else null end), end: (.stopped_at | n), queued_s: (.queued_s | n),
          live: ((.state // "") | IN("starting", "active", "wrapping")) })' 2>/dev/null || echo '[]')"
  jobs='[]'
  [ -s "${PIPE_STATE_DIR}/job-costs.jsonl" ] && jobs="$(jq -sc --slurpfile L <(printf '%s' "$llm") "$_STATS_JOB_ROW"'map(jobrow($L[0]))' "${PIPE_STATE_DIR}/job-costs.jsonl" 2>/dev/null || echo '[]')"
  # Quick answers from the answer runner (lib/answer.sh): one row each, so Spend counts them.
  local asks='[]' athreads='{}'
  # The Slack thread of each answer: written since 2026-10-06, and for older ones from the LLM calls.
  if declare -F db_on >/dev/null && db_on; then
    athreads="$(db_json "SELECT run, max(thread) AS thread FROM llm_calls WHERE run LIKE 'ask-%' AND thread IS NOT NULL GROUP BY run;" \
      | jq -c 'map({key: .run, value: .thread}) | from_entries' 2>/dev/null || echo '{}')"
  fi
  [ -s "${PIPE_STATE_DIR}/answers.jsonl" ] && asks="$(jq -sc --argjson th "$athreads" --slurpfile L <(printf '%s' "$llm") '$L[0] as $llm | map(select(.env != "dev" and (.id | test("^ask-[0-9a-f]{6}$")))) | map({ at, src: "answer", key: .id,
          kind: (if .upgrade then "upgraded" elif .error then "failed" else "answered" end),
          usd: (($llm.runs[.id] // .cost_usd // 0) * 100 | round / 100), min: ((.secs // 0) / 60 | round), secs, turns, model: "", models: ($llm.run_models[.id] // null), pr: false,
          thread: (.thread // $th[.id]), q: (.q // null) })' \
      "${PIPE_STATE_DIR}/answers.jsonl" 2>/dev/null || echo '[]')"
  # Files, not arguments: one argument stops at 128 KB, and the sessions list passed it on 2026-10-03.
  jq -c --slurpfile s <(printf '%s' "${sess:-[]}") --slurpfile j <(printf '%s' "${jobs:-[]}") --slurpfile a <(printf '%s' "${asks:-[]}") \
    --slurpfile l <(printf '%s' "$llm") '.rows += $s[0] + $j[0] + $a[0] | .llm = $l[0]'
}

# _pipeline_prs <state> <limit> <json fields>   The pipeline's PRs, newest first, once each: those with its label, and
# the recent ones its App opened (a repo with no auto label, such as syncstorage-rs, still lists them). GitHub search
# cannot name the App in every org, so the author is matched from a plain list. Exit 1 when both reads fail.
_pipeline_prs() {
  local a b
  a="$(gh pr list --repo "${PIPE_REPO_SLUG:-mozilla/fxa}" --label "${FXA_PR_LABEL:-auto}" --state "$1" --limit "$2" --json "$3" 2>/dev/null)" || a=""
  b="$(gh pr list --repo "${PIPE_REPO_SLUG:-mozilla/fxa}" --state "$1" --limit "$(( $2 < 300 ? 300 : $2 ))" --json "$3,author" 2>/dev/null \
    | jq -c --arg a "${FXA_PR_AUTHOR:-app/fxagent-app}" 'map(select(.author.login == $a) | del(.author))' 2>/dev/null)" || b=""
  [ -n "$a$b" ] || return 1
  # Files, not arguments: 1000 PRs with their urls pass the 128 KB one argument can hold.
  jq -cn --slurpfile a <(printf '%s' "${a:-[]}") --slurpfile b <(printf '%s' "${b:-[]}") --argjson n "$2" \
    '$a[0] as $a | $b[0] as $b | ($a | map(.number)) as $have | $a + ($b | map(select(.number as $x | $have | index($x) | not))) | .[0:$n]'
}

# _stats_prs_fresh <file>   The PR list was read in the last 10 minutes.
_stats_prs_fresh() { [ -s "$1" ] && [ $(( $(date +%s) - $(_mtime "$1") )) -le 600 ]; }

# _stats_prs_refresh <state dir>   Read the loaded team's PR list into <dir>/prs.json when it is older than
# 10 minutes: the list takes about 6 s to read. A failed read keeps the last list. A read-only team has no PRs.
_stats_prs_refresh() {
  local f="$1/prs.json" t=""
  [ "${PIPE_PR_OPEN:-1}" != 0 ] || return 0
  ! _stats_prs_fresh "$f" || return 0
  t="$(mktemp "${f}.XXXXXX")"
  if _pipeline_prs all 1000 number,title,headRefName,state,createdAt,mergedAt,closedAt,mergedBy,additions,deletions,url > "$t" \
     && jq -e 'type == "array"' "$t" >/dev/null 2>&1; then mv "$t" "$f"; else rm -f "$t"; fi
}

# _stats_prs_list <state dir> <team> <repo>   The dir's PR list for the PRs tab, each PR with its repo (from its url;
# <repo> for a list read before the url was) and team, and its ticket's assignee and status from the dir's *.jira.json.
_stats_prs_list() {
  [ -s "$1/prs.json" ] || return 0
  # One jq for all the files: a jq for each file made the stats feed miss its 30 s limit.
  local jm; jm="$(jq -nc 'reduce inputs as $x ({}; . + {(input_filename | sub(".*/"; "") | sub("\\.jira\\.json$"; "")): $x})' \
    "$1"/*.jira.json 2>/dev/null)" || jm='{}'
  jq -c --argjson jm "$jm" --arg team "$2" --arg repo "$3" 'map({ n: .number, title, state, created: .createdAt, merged: .mergedAt, closed: .closedAt,
      by: (.mergedBy.login // null), add: .additions, del: .deletions,
      repo: ([.url // "" | capture("github.com/(?<r>[^/]+/[^/]+)/pull/") | .r] | first // $repo), team: $team,
      src: (if (.headRefName | startswith("agent-")) then "slack" else "pipeline" end),
      key: (if (.headRefName | test("^[A-Za-z][A-Za-z0-9]+-[0-9]+$")) and (.headRefName | startswith("agent-") | not) then (.headRefName | ascii_upcase) else .headRefName end) }) | map(. + {jira: ($jm[.key] // null)})' \
    "$1/prs.json" 2>/dev/null || true
}

# _stats_add_prs   Every team's PRs and their outcome, for the PRs tab: this team's list, read here, and each other
# team's list from its own state folder.
_stats_add_prs() {
  local f="${PIPE_STATE_DIR}/prs.json" teams="" p="" d="" lists="" at=null
  _stats_prs_refresh "$PIPE_STATE_DIR"
  teams="$(_stats_teams)"
  # Another team's list needs its repo and token (the gh wrapper mints it for FXA_PIPELINE). A new ctl process
  # loads the team: a second pipeline_load in this shell keeps FxA's PIPE_REPO_SLUG. It refreshes in the
  # background, so four reads do not pass the feed's 30 s limit; the feed shows the list that is there.
  for p in $teams; do
    d="${HOME}/.claude/state/${p}"
    ! _stats_prs_fresh "$d/prs.json" || continue
    # A read-only team writes no list and a failed read keeps the old one: try each team at most every 10 minutes.
    [ ! -e "$d/prs.tried" ] || [ $(( $(date +%s) - $(_mtime "$d/prs.tried") )) -ge 600 ] || continue
    touch "$d/prs.tried"
    ( [ ! -d "$d/prs.lock" ] || [ $(( $(date +%s) - $(_mtime "$d/prs.lock") )) -lt 600 ] || rmdir "$d/prs.lock"
      mkdir "$d/prs.lock" || exit 0
      trap 'rmdir "$d/prs.lock"' EXIT
      "${SCRIPT_DIR:-.}/fxa-sandbox-ctl" --pipeline "$p" snapshot --prs-refresh ) </dev/null >/dev/null 2>&1 &
  done
  lists="$(_stats_prs_list "$PIPE_STATE_DIR" "${PIPE_PROFILE:-fxa}" "${PIPE_REPO_SLUG:-mozilla/fxa}"
    for p in $teams; do _stats_prs_list "${HOME}/.claude/state/${p}" "$p" ""; done)"
  # No list at all (gh failed from the start) is null, not empty; prs_at is this team's list time (it
  # refreshes every 10 min), so a page can tell an old list from a live one.
  [ -n "$lists" ] || { jq -c '.prs = null | .prs_at = null'; return; }
  [ ! -s "$f" ] || at="$(_mtime "$f")"
  # A PR is one (repo, number): a team that shares a repo lists it too. Its team is the team of the work on it,
  # else the list's team.
  jq -c --slurpfile p <(printf '%s\n' "$lists") --argjson at "$at" '
    ((.rows // []) | map(select(.prn != null and .prr != null)) | map({key: "\(.prr)#\(.prn)", value: .profile}) | from_entries) as $tm
    | .prs = ($p | add | reduce .[] as $x ({}; .["\($x.repo)#\($x.n)"] //= $x) | [.[]]
        | map(.team = ($tm["\(.repo)#\(.n)"] // .team)) | sort_by(.created) | reverse)
    | .prs_at = $at'
}

# _stats_add_load   Slack sessions per day: the most live at once (from start and stop
# times; a session with no stop time before stopped_at was recorded is left out),
# the requests that waited at the cap, the longest wait, and the ones dropped.
_stats_add_load() {
  local drops='[]'
  if declare -F db_on >/dev/null && db_on; then drops="$(db_json "SELECT substr(at, 1, 10) AS day, count(*) AS n FROM errors WHERE kind = 'queue_dropped' GROUP BY 1;")" || drops='[]'
  elif [ -s "${ERRORS_FILE:-}" ]; then drops="$(jq -sc 'map(select(.kind == "queue_dropped")) | group_by(.at[0:10]) | map({day: .[0].at[0:10], n: length})' "$ERRORS_FILE" 2>/dev/null || echo '[]')"; fi
  jq -c --argjson cap "$(_session_cap)" --argjson drops "${drops:-[]}" --argjson now "$(date +%s)" '
    [.rows[] | select((.src == "slack" or .src == "depfix") and .t0 != null and (.end != null or .live))] as $s
    | ([$s[] | {t: .t0, d: 1}, {t: (.end // $now), d: -1}] | sort_by(.t, .d)
       | reduce .[] as $e ({cur: 0, peak: {}}; ($e.t | floor | todate | .[0:10]) as $day
           # A day starts from the sessions still live at its start, not from zero.
           | .peak[$day] = ([(.peak[$day] // .cur), (.cur + $e.d)] | max) | .cur += $e.d) | .peak) as $peak
    | ([.rows[] | select((.src == "slack" or .src == "depfix") and (.queued_s // 0) > 0)] | group_by(.at[0:10])
       | map({key: .[0].at[0:10], value: {queued: length, wait_max_s: (map(.queued_s) | max)}}) | from_entries) as $q
    | ($drops | map({key: .day, value: .n}) | from_entries) as $dr
    | .load = {cap: $cap, days: ([$peak, $q, $dr] | map(keys) | add | unique | .[-14:]
        | map({day: ., peak: ($peak[.] // 0), queued: ($q[.].queued // 0), wait_max_s: ($q[.].wait_max_s // 0), dropped: ($dr[.] // 0)}))}'
}

# The pipeline's passes by day (from passes.jsonl): what woke them, merges and rejects, and the
# passes' own spend; and each ticket's wait from first queued to first run, PR and merge
# (queued-at files against the run log and .prs, so _stats_add_prs runs first).
_stats_add_pipeline() {
  local passes='[]' waits
  [ -s "${PIPE_STATE_DIR}/passes.jsonl" ] && passes="$(jq -sc 'group_by(.at | todate | .[0:10]) | map({day: (.[0].at | todate | .[0:10]),
      passes: length, work: (map(select(.work)) | length), max_queued: (map(.queued) | max), inflight: (last | .inflight),
      awaiting: (last | .awaiting), merged: (map(.merged // 0) | add), rejected: (map(.rejected // 0) | add),
      woke: (map(.woke // {} | to_entries[]) | group_by(.key) | map({key: .[0].key, value: (map(.value) | add)}) | from_entries)}) | .[-14:]' "${PIPE_STATE_DIR}/passes.jsonl" 2>/dev/null || echo '[]')"
  # Each queued ticket's wait to its first run, in one jq: a read of the runs file for each ticket took 10 s.
  waits="$({ grep -H '' "${PIPE_STATE_DIR}"/*.queued-at 2>/dev/null || true; } | jq -Rsc --slurpfile runs "$PIPE_RUNS_FILE" '
    ($runs | map(select(.recorded_at != null)) | group_by(.issue) | map({key: (.[0].issue | tostring), value: (map(.recorded_at) | min)}) | from_entries) as $first
    | [split("\n")[] | capture("^(?:[^:]*/)?(?<k>[^/:]+)\\.queued-at:(?<q>.*)$")? | .q |= gsub("[^0-9]"; "") | select(.q != "")
       | (.q | tonumber) as $q | $first[.k] as $r | select($r != null)
       | {key: .k, q: $q, hours: ((($r | fromdate? // $q) - $q) / 3600 | . * 10 | round / 10)}]' 2>/dev/null)" || waits='[]'
  jq -c --argjson p "${passes:-[]}" --argjson w "$waits" '
    def h($t; $q): if $t == null then null else ((($t | fromdate? // null) // $q) - $q) / 3600 | if . < 0 then null else . * 10 | round / 10 end end;
    ((.prs // []) | map({key: .key, value: .}) | from_entries) as $pr
    | ([.rows[]? | select(.src == "pass" and .kind == "pass")] | group_by(.at[0:10]) | map({key: .[0].at[0:10], value: (map(.usd // 0) | add | . * 100 | round / 100)}) | from_entries) as $pu
    | .pipeline = {days: ($p | map(. + {usd: ($pu[.day] // 0)})),
    waits: ($w | map(select(.hours >= 0) | $pr[.key] as $r | . + {pr_hours: h($r.created; .q), merge_hours: h($r.merged; .q)} | del(.q))),
    retried: ([.tickets[]? | select((.attempts // 0) > 1)] | length), tickets: (.tickets | length)}'
}

# Fix attempts and feedback rounds live in the pipeline's state files.
_stats_add_rounds() {
  # All the counter files in one jq; an empty file counts as 0, as a missing one does.
  local rounds; rounds="$({ grep -H '' "${PIPE_STATE_DIR}"/*.attempts "${PIPE_STATE_DIR}"/*.feedback-rounds "${PIPE_STATE_DIR}"/*.feedback-admin-rounds "${PIPE_STATE_DIR}"/*.feedback-waiting 2>/dev/null || true; } | jq -Rsc '
    [split("\n")[] | capture("^(?:[^:]*/)?(?<k>[^/.:]+)\\.(?<w>[^/:]+):(?<n>.*)$")?]
    | reduce .[] as $x ({}; .[$x.k][$x.w] = ($x.n | gsub("[^0-9]"; "") | .[0:10] | if . == "" then 0 else tonumber end))' 2>/dev/null)" || rounds='{}'
  # review_waiting: seconds left in a person's review window (gh_feedback writes its end), null when none.
  jq -c --argjson r "$rounds" --argjson now "$(date +%s)" '.tickets |= with_entries(.value += { attempts: ($r[.key].attempts // 0), feedback_rounds: ($r[.key]["feedback-rounds"] // 0),
    admin_rounds: ($r[.key]["feedback-admin-rounds"] // 0),
    review_waiting: (($r[.key]["feedback-waiting"] // 0) - $now | if . > 0 then . else null end) })'
}

_snapshot_telemetry() {
  [ -f "$PIPE_RUNS_FILE" ] || { echo 'null'; return 0; }
  jq -s '{ runs: length,
           tickets: ([.[].issue] | unique | length),
           cost_usd: ([.[].cost_usd // 0] | add | .*100 | round / 100),
           median_minutes: ([.[].wall_seconds // 0 | select(. > 0)] | sort | if length == 0 then null else (.[length/2|floor] / 60 | round) end),
           last_recorded: ([.[].recorded_at] | max) }' "$PIPE_RUNS_FILE" 2>/dev/null || echo 'null'
}

# _snapshot_runner_row <meta> <now>   One TSV row per launched runner, none if its VM is gone.
_snapshot_runner_row() {
  local meta="$1" now="$2"
  local NAME="" WORKSPACE="" STARTED="" BASE=""
  # shellcheck source=/dev/null
  source "$meta" 2>/dev/null
  [ -n "$NAME" ] && [ -n "$WORKSPACE" ] || return 0
  # Session runners have their own rows; their run dir is not a checkout to pull into.
  case "$WORKSPACE" in "${SESSION_DIR}"/*) return 0 ;; esac
  vm_is_running "$NAME" 2>/dev/null || return 0
  local key branch slot alive stage line files stat_line handoff agent base_ok head elapsed
  branch="$(git -C "$WORKSPACE" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '')"
  key="$(worktree_key_for "$branch" 2>/dev/null || echo '')"
  # No branch means the slot is gone or unreadable; there is nothing to show.
  [ -n "$branch" ] && [ -n "$key" ] || return 0
  slot="$(basename "$WORKSPACE")"
  # finish is committing on this slot: no git reads either, they take the index lock.
  if worktree_finishing "$WORKSPACE"; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$NAME" "$key" "$branch" "$slot" "true" "squashing" "host is committing" "" "0" "" "true" "null" "null"
    return 0
  fi
  _worktree_pull_if_remote "$WORKSPACE"
  if agent_alive "$NAME" 2>/dev/null; then alive=true; else alive=false; fi
  line="$(pipeline_progress "$key" 2>/dev/null || echo "$key unknown")"
  stage="$(printf '%s' "$line" | cut -d' ' -f2)"
  files="$(git -C "$WORKSPACE" status --porcelain 2>/dev/null | grep -vcE '^\?\? (\.fxa-|ai/?$|\.claude(/|$)|packages/fxa-auth-server/config/newKey\.json)' || true)"
  files="$(printf '%s' "$files" | head -1 | tr -dc '0-9')"
  stat_line="$(git -C "$WORKSPACE" diff --shortstat 2>/dev/null | tr -d '\n')"
  [ -f "${WORKSPACE}/.fxa-auto-done.json" ] && handoff=true || handoff=false
  agent="$(_snapshot_agent_json "${WORKSPACE}/.fxa-auto-claude.jsonl" "$now")"
  head="$(git -C "$WORKSPACE" rev-parse HEAD 2>/dev/null || echo '')"
  if [ -z "$BASE" ]; then base_ok=null; elif [ "$BASE" = "$head" ]; then base_ok=true; else base_ok=false; fi
  # STARTED is UTC (the Z); parse it as such or the elapsed time is off by the zone.
  elapsed="$( [ -n "$STARTED" ] && echo $(( now - $(_epoch_of "$STARTED" 2>/dev/null || echo "$now") )) || echo '' )"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$NAME" "$key" "$branch" "$slot" "$alive" "$stage" "$(printf '%s' "$line" | cut -d' ' -f3-)" \
    "$elapsed" "${files:-0}" "$stat_line" "$handoff" "$base_ok" "${agent:-null}"
}

# _snapshot_sessions <now>   Session records plus what each agent is doing.
# Every session the host keeps is listed: paused and PR-open ones are not over,
# and session_prune bounds the list at FXA_SESSION_RETAIN_DAYS. A dev or dry-run
# session is listed only while it is live (fxadb.is_over_test).
_snapshot_sessions() {
  local now="$1" f tmp live db=""; tmp="$(mktemp -d)"
  # Only a live session needs its own shell (it probes the runner over ssh).
  if declare -F db_on >/dev/null && db_on; then
    db="$FXA_DB"
    live="$(db_value "SELECT key FROM sessions WHERE state IN ('starting', 'active', 'wrapping') ORDER BY key;" | sed "s|.*|${SESSION_DIR}/&.json|")"
  else
    live="$(jq -r 'select(.state == "starting" or .state == "active" or .state == "wrapping") | input_filename' "$SESSION_DIR"/agent-*.json 2>/dev/null)"
  fi
  for f in $live; do
    [ -f "$f" ] || continue
    ( _snapshot_session_row "$f" "$now" > "${tmp}/$(basename "$f")" 2>/dev/null ) &
  done
  # The rest in one process: a shell and several jq per row took 11 s at 500 sessions.
  _snapshot_quiet_rows "$db" > "${tmp}/quiet.rows" 2>/dev/null || true
  wait
  # No rows is the normal case; cat's failure must not add a second [].
  { cat "$tmp"/*.json "${tmp}/quiet.rows" 2>/dev/null || true; } | jq -s -c 'sort_by(-(.created // 0))'
  rm -rf "$tmp"
}

# _snapshot_quiet_rows [db]   Every session that is not live, as JSON lines: the record
# with its request (300 chars) and media, the same shape a live row has. With a
# database path, the records come from the store, else from the files.
_snapshot_quiet_rows() {
  python3 -c '
import json, os, sys
d = sys.argv[1]; live = {"starting", "active", "wrapping"}
sys.path.insert(0, sys.argv[3]); import fxadb
def records():
    if sys.argv[2]:
        for r in fxadb.connect(sys.argv[2], readonly=True).execute("SELECT key, data FROM sessions"):
            yield json.loads(r["data"])
        return
    for n in os.listdir(d):
        if n.startswith("agent-") and n.endswith(".json"):
            try:
                yield json.load(open(os.path.join(d, n)))
            except (OSError, ValueError):
                pass
for rec in records():
    if rec.get("state") not in live and not fxadb.is_over_test(rec):
        print(json.dumps(fxadb.session_row(rec, d)))
' "$SESSION_DIR" "${1:-}" "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
}

_snapshot_session_row() {
  local f="$1" now="$2" key name agent=null alive=false t mtime
  key="$(jq -r .key "$f")"; name="$(worktree_branch_for "$key")"
  if session_live "$key" && vm_is_running "$name" 2>/dev/null; then
    t="$(mktemp)"
    # First line is the transcript's mtime on the runner: the local copy's is always now.
    _session_sh "$name" 'f=/workspace/.fxa-auto-claude.jsonl; stat -c %Y "$f" 2>/dev/null || echo 0; tail -n 2000 "$f" 2>/dev/null' > "$t" 2>/dev/null || true
    mtime="$(head -1 "$t" | tr -dc '0-9')"
    agent="$(tail -n +2 "$t" > "${t}.j"; _snapshot_agent_json "${t}.j" "$now")"
    [ -n "$mtime" ] && [ "$mtime" -gt 0 ] && [ "$agent" != null ] && \
      agent="$(jq -c --argjson i "$(( now > mtime ? now - mtime : 0 ))" '.idle_seconds = $i' <<< "$agent")"
    # The proxy's total so far: the transcript prices the main agent only, and only its last 2000 events.
    [ "$agent" != null ] && agent="$(_session_proxy_cost "$key" "$agent")"
    rm -f "$t" "${t}.j"
    _session_turn_running "$key" && alive=true
  fi
  # Media the host kept, oldest first, with each file's time so the conversation can place it.
  # Each stage may find nothing; a fallback here would print a second [] and drop the row.
  local media; media="$( { cd "${SESSION_DIR}/${key}.media" 2>/dev/null && for m in *; do
      [[ "$m" =~ ^[A-Za-z0-9._-]{1,120}\.(png|jpe?g|gif|webp|mp4|webm)$ ]] || continue
      printf '%s\t%s\n' "$(_mtime "$m")" "$m"
    done; } | jq -R 'split("\t") | {at: (.[0] | tonumber), name: .[1]}' | jq -sc 'sort_by(.at)' )"
  jq -c --argjson agent "${agent:-null}" --argjson alive "$alive" --argjson media "${media:-[]}" \
    --arg request "$(head -c 300 "${SESSION_DIR}/${key}.prompt.md" 2>/dev/null)" \
    '. + {agent: $agent, agent_alive: $alive, request: $request, media: $media}' "$f"
}

# snapshot_agents_json   The fast feed: runners, pool and instances, with no Jira
# or GitHub, so it can run every 30 s while the slow full snapshot runs every few
# minutes. The page merges the two by key.
# _snapshot_slots   Sets the caller's free (a JSON list) and cap. A slot read that fails (the Jira inflight
# read) is "slots unknown": cap and free null, not 0 and [], so the page says neither "no slot is free" nor "held".
_snapshot_slots() {
  local slots frc=0; slots="$(cmd_freeslots 2>/dev/null)" || frc=$?
  free="$(printf '%s' "$slots" | jq -R -s 'split("\n") | map(select(length > 0))')"
  # The cap from this one slot list, as cmd_launchcap computes it: a second Jira read could fail and read 0.
  if [ "$frc" = 0 ]; then
    cap="$( [ "${FXA_VM_BACKEND:-tart}" = gce ] && echo "${PIPE_MAX_LAUNCHES_GCE:-5}" || echo "${PIPE_MAX_LAUNCHES_TART:-1}" )"
    local n; n="$(printf '%s' "$slots" | grep -c . || true)"; if [ "${n:-0}" -lt "$cap" ]; then cap="${n:-0}"; fi
  else cap=null; free=null; fi
}

snapshot_agents_json() {
  local started now; started="$(date +%s)"; now="$started"
  # Fill the instance-state memo here, in the parent shell, so every $(...)
  # below inherits it instead of paying its own instance list.
  vm_is_running __prime >/dev/null 2>&1 || true
  local meta tmp; tmp="$(mktemp -d)"
  # One subshell per runner: each pays an rsync and an ssh through IAP, about
  # six seconds apiece, and the feed should cost one runner's worth, not the sum.
  for meta in "${LOG_DIR}"/*.meta; do
    [ -f "$meta" ] || continue
    ( _snapshot_runner_row "$meta" "$now" > "${tmp}/$(basename "$meta").row" 2>/dev/null ) &
  done
  wait
  [ -n "${FXA_SNAPSHOT_TIMING:-}" ] && echo "runners: $(( $(date +%s) - started ))s" >&2
  # No row files when no runner is up; cat then fails and set -e would end the feed.
  local rows; rows="$(cat "${tmp}"/*.row 2>/dev/null || true)"; rm -rf "$tmp"
  local runners; runners="$(printf '%s' "$rows" | jq -R -s 'split("\n") | map(select(length > 0) | split("\t"))
    | map({ name: .[0], key: .[1], branch: .[2], slot: .[3], agent_alive: (.[4] == "true"),
            stage: .[5], detail: (.[6] // ""),
            elapsed_seconds: (if (.[7] // "") == "" then null else (.[7] | tonumber) end),
            files_changed: ((.[8] // "0") | tonumber? // 0), diffstat: (.[9] // ""),
            handoff: (.[10] == "true"),
            base_ok: (if .[11] == "true" then true elif .[11] == "false" then false else null end),
            agent: ((.[12] // "null") | fromjson? // null) })')"
  local instances pool free cap today
  instances="$(_snapshot_instances)"
  [ -n "${FXA_SNAPSHOT_TIMING:-}" ] && echo "instances: $(( $(date +%s) - started ))s" >&2
  pool="$(_snapshot_pool)"
  [ -n "${FXA_SNAPSHOT_TIMING:-}" ] && echo "pool: $(( $(date +%s) - started ))s" >&2
  # jq -R -s prints [] even on empty input: a fallback after it gave "[] []" under pipefail.
  _snapshot_slots
  [ -n "${FXA_SNAPSHOT_TIMING:-}" ] && echo "slots: $(( $(date +%s) - started ))s" >&2
  today="$(_snapshot_today)"
  # sessions goes to jq as a file below: as an argument it passed the 128 KB limit (exit 126).
  local sessions fcs; sessions="$(_snapshot_sessions "$now")"; fcs="$(_fc_state)"
  [ -n "${FXA_SNAPSHOT_TIMING:-}" ] && echo "sessions: $(( $(date +%s) - started ))s" >&2
  jq -n --arg at "$(date -u +%FT%TZ)" --argjson secs "$(( $(date +%s) - started ))" \
    --arg backend "${FXA_VM_BACKEND:-tart}" \
    --arg zone "$( [ "${FXA_VM_BACKEND:-tart}" = gce ] && printf '%s' "$FXA_GCE_ZONE" )" \
    --argjson hourly "${FXA_GCE_HOURLY_USD:-0.13}" --argjson cap "${cap:-0}" \
    --argjson mgr "${FXA_MANAGER_HOURLY_USD:-0}" --arg fcs "$fcs" --argjson fc "$( [ "$fcs" = up ] && echo "${FXA_FC_HOURLY_USD:-1.12}" || echo 0 )" \
    --argjson runners "$runners" --argjson instances "$instances" --argjson pool "$pool" \
    --argjson free "$free" --argjson today "$today" --slurpfile sessions <(printf '%s' "${sessions:-[]}") \
    '{ generated_at: $at, took_seconds: $secs, backend: $backend,
       zone: (if $zone == "" then null else $zone end),
       launchcap: $cap, free_slots: $free, pool: $pool, instances: $instances,
       runner_hourly_usd: (if $backend == "gce" then ($instances | map(select(.state == "running" and .where != "firecracker")) | length) * $hourly else 0 end),
       infra_hourly_usd: ($mgr + $fc), infra: {manager: $mgr, firecracker_host: $fc, fc_state: $fcs},
       runners: $runners, sessions: $sessions[0], session_cap: '"$(_session_cap)"',
       session_idle_seconds: '"${FXA_SESSION_IDLE_SECONDS:-600}"', session_max_run_seconds: '"${FXA_SESSION_MAX_RUN_SECONDS:-14400}"',
       session_models: { claude: "'"${FXA_AGENT_MODEL:-claude-opus-5-5}"'", codex: "'"${FXA_CODEX_MODEL:-gpt-6-astra}"'" },
       today: $today }'
}

# _snapshot_today   Runs recorded today (UTC). The footer keeps all time.
_snapshot_today() {
  [ -f "$PIPE_RUNS_FILE" ] || { echo 'null'; return 0; }
  # The passes and triage runs themselves (infra/gce/claude-job.sh), today.
  local jobs; jobs="$(jq -s --arg d "$(date -u +%F)" 'map(select((.at // "") | startswith($d)))
    | {runs: length, cost_usd: ([.[].cost_usd // 0] | add // 0 | .*100 | round / 100)}' \
    "${PIPE_STATE_DIR}/job-costs.jsonl" 2>/dev/null || echo null)"
  jq -s --arg d "$(date -u +%F)" --argjson jobs "${jobs:-null}" '
    map(select((.recorded_at // "") | startswith($d))) |
    { runs: length, tickets: ([.[].issue] | unique | length),
      cost_usd: ([.[].cost_usd // 0] | add // 0 | .*100 | round / 100),
      prs: ([.[].pr] | map(select(. != null)) | unique | length),
      median_minutes: ([.[].wall_seconds // 0 | select(. > 0)] | sort | if length == 0 then null else (.[length/2|floor] / 60 | round) end),
      jobs: $jobs }' \
    "$PIPE_RUNS_FILE" 2>/dev/null || echo 'null'
}

# snapshot_json   Every stage in one document. A section that fails to fetch is
# null, not empty, so the page says "unknown" instead of a confident zero.
snapshot_json() {
  vm_is_running __prime >/dev/null 2>&1 || true
  pipeline_require || return 1
  local started; started="$(date +%s)"

  # One call per state returns keys and summaries, so titles cost no extra request.
  local queue_items inflight_items done_items blocked_items
  # A profile whose scope fails (no Jira project) shows no tickets; the rest of the snapshot still runs.
  queue_items="$(jira_queue_items)" || queue_items=null
  # Skips are checked against the whole queue: with an epic focus the list above
  # holds only its children, and every other skip looked stale.
  local all_queue_items q; q="$(pipeline_queue_jql all)" && all_queue_items="$(jira_items_json "$q")" || all_queue_items=null
  inflight_items="$(jira_items_in_state inflight)" || inflight_items=null
  done_items="$(jira_items_in_state done)" || done_items=null
  # A blocked ticket someone closed or cancelled keeps its label (drain still reads it), but nobody waits on it.
  blocked_items="$(jira_items_in_state blocked 'statusCategory != Done')" || blocked_items=null

  local queue inflight_keys done_keys
  queue="$(printf '%s' "$queue_items" | jq -r '.[]?.key // empty' 2>/dev/null || echo '')"
  inflight_keys="$(printf '%s' "$inflight_items" | jq -r '.[]?.key // empty' 2>/dev/null || echo '')"
  done_keys="$(printf '%s' "$done_items" | jq -r '.[]?.key // empty' 2>/dev/null || echo '')"

  local pool skipped inflight review telem freeslots instances
  pool="$(_snapshot_pool)"
  instances="$(_snapshot_instances)"
  skipped="$(_snapshot_skipped)"
  # The facts for the keys the page lists: Jira-blocked, ready and skipped (never another key's files).
  local facts; facts="$(_snapshot_facts $( { printf '%s' "$blocked_items" | jq -r '.[]?.key // empty' 2>/dev/null; printf '%s' "$queue_items" | jq -r '.[]?.key // empty' 2>/dev/null
      printf '%s' "$skipped" | jq -r '.[]?.key // empty' 2>/dev/null; } | grep -E '^[A-Z][A-Z0-9]+-[0-9]+$' | sort -u))"
  [ -n "$facts" ] || facts='{}'
  inflight="$(_snapshot_inflight "$inflight_keys")"
  # A failed Jira read of a state is unknown (null), not an empty list, so the page never shows a false 0.
  if [ "$done_items" = "null" ]; then review=null; else review="$(gh_pr_states_json "$done_keys")"; fi
  # Every open PR with the pipeline's label, whatever its ticket's state: the
  # review list holds only `done` tickets, so the page looked short of GitHub's.
  local open_prs; open_prs="$(_pipeline_prs open 100 number,headRefName,title,createdAt \
    | jq -c 'map({number, title, created: .createdAt, branch: .headRefName,
        key: (.headRefName | ascii_upcase | capture("^(?<k>[A-Z][A-Z0-9]+-[0-9]+)$").k // null)})' 2>/dev/null || echo null)"
  # Recently merged PRs with the label, for the page's Done tab.
  local merged_cap=30 merged_prs; merged_prs="$(_pipeline_prs merged "$merged_cap" number,headRefName,title,createdAt,mergedAt,mergedBy \
    | jq -c 'map({number, title, created: .createdAt, merged: .mergedAt, merged_by: (.mergedBy.login // null),
        key: (.headRefName | ascii_upcase | capture("^(?<k>[A-Z][A-Z0-9]+-[0-9]+)$").k // null)})' 2>/dev/null || echo null)"
  local inflight_prs=null; [ "$inflight_items" = "null" ] || inflight_prs="$(gh_pr_states_json "$inflight_keys")"
  telem="$(_snapshot_telemetry)"
  # Known repo-infrastructure reds, so the page groups them instead of blaming
  # each PR. gh_red_infra caches per head sha, so this reads each log once.
  local infra='{}' k why
  for k in $(printf '%s' "$review" | jq -r '.[]? | select(.fail > 0) | .key' 2>/dev/null); do
    why="$(gh_red_infra "$k" 2>/dev/null)" && infra="$(jq -c --arg k "$k" --arg w "$why" '. + {($k): $w}' <<<"$infra")"
  done
  # A conflicted PR whose automatic yarn.lock fix failed (precheck noted 'relock FAILED'): a person
  # runs relock, so the page must not say the next pass rebases it.
  local relock='{}' note
  for k in $(printf '%s' "$review" | jq -r '.[]? | select(.mergeable == "CONFLICTING") | .key // empty' 2>/dev/null); do
    note="$(cat "${PIPE_STATE_DIR}/${k}.drain-noted" 2>/dev/null || true)"
    case "$note" in *"relock FAILED"*) relock="$(jq -c --arg k "$k" --arg w "$note" '. + {($k): $w}' <<<"$relock")" ;; esac
  done
  local hold; hold="$(pipeline_holding_new && cat "$(pipeline_hold_marker)" || true)"
  # A failed inflight read gives an empty owner list, and worktree_free_slots
  # then calls every idle slot claimable. Report unknown instead.
  if [ "$inflight_items" = "null" ]; then
    freeslots="null"
  else
    # A rebase round holds its slot with a marker, not the inflight label.
    freeslots="$(worktree_free_slots "$( { printf '%s\n' "$inflight_keys"; pipeline_rebasing_keys; } | tr '[:lower:]' '[:upper:]')" \
                 | jq -R -s 'split("\n") | map(select(length > 0))')"
  fi
  local rebasing; rebasing="$(pipeline_rebasing_keys | jq -R -s 'split("\n") | map(select(length > 0))')"

  jq -n \
    --arg at "$(date -u +%FT%TZ)" \
    --arg pipeline "$PIPE_NAME" \
    --arg repo "$PIPE_REPO_SLUG" \
    --argjson secs "$(( $(date +%s) - started ))" \
    --argjson items "$queue_items" \
    --argjson allitems "$all_queue_items" \
    --argjson openprs "${open_prs:-null}" \
    --argjson mergedprs "${merged_prs:-null}" \
    --argjson inflight_items "$inflight_items" \
    --argjson done_items "$done_items" \
    --argjson blocked "$blocked_items" \
    --argjson health "$(pipeline_health_json)" \
    --argjson roundcap "${_FXA_ROUND_CAP:-2}" \
    --argjson fbcap "${PIPE_REVIEW_ROUNDS:-${_FXA_ROUND_CAP:-2}}" --argjson admincap "${PIPE_ADMIN_REVIEW_ROUNDS:-${_FXA_ADMIN_ROUND_CAP:-10}}" \
    --argjson facts "$facts" \
    --argjson lastpass "$(_snapshot_last_pass)" \
    --argjson skipped "$skipped" \
    --argjson pool "$pool" \
    --argjson freeslots "$freeslots" \
    --argjson rebasing "$rebasing" \
    --argjson inflight "$inflight" \
    --argjson inflight_prs "$inflight_prs" \
    --argjson review "$review" \
    --argjson telemetry "$telem" \
    --argjson infra "$infra" --argjson relock "$relock" \
    --arg hold "$hold" \
    --arg focus "$(pipeline_focus_key || true)" \
    --argjson instances "$instances" \
    --arg backend "${FXA_VM_BACKEND:-tart}" \
    --arg zone "$( [ "${FXA_VM_BACKEND:-tart}" = gce ] && printf '%s' "$FXA_GCE_ZONE" )" \
    --argjson mcap "$merged_cap" \
    --arg t_profile "${PIPE_PROFILE:-}" --arg t_name "${PIPE_LABEL:-${PIPE_PROFILE:-}}" --arg t_site "${PIPE_JIRA_SITE:-}" \
    --arg t_queue "${PIPE_QUEUE_LABEL:-${PIPE_LABEL_PREFIX:-}}" --arg t_pr "${FXA_PR_LABEL:-auto}" --arg t_repo "${PIPE_REPO_SLUG:-}" \
    'def nn: if . == "" then null else . end;
     ($skipped | map(.key)) as $skipkeys
     | ($items // []) as $q
     | { generated_at: $at, pipeline: $pipeline, repo: $repo, took_seconds: $secs,
         backend: $backend, zone: (if $zone == "" then null else $zone end),
         instances: $instances,
         # The page names and links the pipeline from this allowlist only: jira_site is its one host value.
         team: { profile: ($t_profile | nn), name: ($t_name | nn), jira_site: ($t_site | nn),
                 queue_label: ($t_queue | nn), pr_label: ($t_pr | nn), repo: ($t_repo | nn) },
         queue: { total: (if $items == null then null else ($q | length) end),
                  fetch_failed: ($items == null),
                  ready:   [$q[] | select(.key as $k | ($skipkeys | index($k)) == null) | . + {queued_at: ($facts[.key].queued_at // null)}],
                  skipped: [($allitems // $q) as $all | ($all | map(.key)) as $ak | ($q | map(.key)) as $qk
                            | $skipped[] as $s
                            | $s + {summary: (($all[] | select(.key == $s.key) | .summary) // null),
                                    queued_at: ($facts[$s.key].queued_at // null),
                                    # An old record has no kind: the regex the page used before, and a hold is depends_on.
                                    kind: ($facts[$s.key].skip_kind // (if $s.held_by != null then "depends_on"
                                            elif ($s.reason | test("^underspecified"; "i")) then "underspecified"
                                            elif ($s.reason | test("^already satisfied"; "i")) then "already_done"
                                            elif ($s.reason | test("^blocked"; "i")) then null else "needs_decision" end)),
                                    in_queue: (($ak | index($s.key)) != null),
                                    in_focus: (($qk | index($s.key)) != null)}] },
         blocked: (if $blocked == null then null else [$blocked[] | . + {blocked_reason:
                    ($facts[.key].why // {kind: "jira", text: "blocked in Jira", at: null})}] end),
         open_prs: $openprs,
         merged_prs: $mergedprs,
         health: $health,
         limits: { attempts: $roundcap, feedback_rounds: $fbcap, admin_rounds: $admincap, merged_prs: $mcap },
         last_pass: $lastpass,
         inflight_fetch_failed: ($inflight_items == null),
         inflight_prs_failed: ($inflight_prs == null),
         done_fetch_failed: ($done_items == null),
         pool: $pool, free_slots: $freeslots, rebasing: $rebasing,
         inflight: [$inflight[] as $i
                    | $i
                      + {summary: ((($inflight_items // [])[] | select(.key == $i.key) | .summary) // null)}
                      + (((($inflight_prs // [])[] | select(.key == $i.key))
                          | {pr, pr_state: .state, ok, fail, running, review_decision: .review})
                         // {pr: null, pr_state: null, ok: 0, fail: 0, running: 0, review_decision: null})],
         review: (if $review == null then null else $review | map(. + {infra: ($infra[.key] // null), relock_failed: ($relock[.key] // null)}) end),
         mode: { newtickets: (if $hold == "" then "on" else "off" end),
                 newtickets_note: (if $hold == "" then null else $hold end),
                 focus: (if $focus == "" then null else $focus end) },
         telemetry: $telemetry }'
}

# _fc_state   The Firecracker host for the Sandboxes page: none (no host set), up or down.
_fc_state() {
  [ -n "${FXA_FC_HOST:-}" ] || { echo none; return; }
  declare -F _fc_up >/dev/null && _fc_up && echo up || echo down
}
