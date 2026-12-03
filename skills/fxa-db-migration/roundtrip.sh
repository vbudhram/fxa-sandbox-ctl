#!/usr/bin/env bash
# roundtrip.sh [repo dir] [base ref]   Prove each new migration on the sandbox's MySQL: the rules (check.sh), the
# forward patch, the reverse back to the old schema, and the forward again. Prints the schema change for the PR body.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)" repo="${1:-/workspace}" base="${2:-origin/main}"
dbs="packages/db-migrations/databases" out="${TMPDIR:-/tmp}/fxa-db-migration" ok=1
sql() { node "${here}/run-sql.mjs" "$repo" "$@"; }

# _reverse_sql <file>   The SQL in a commented-out reverse patch: the commented lines that start with an upper-case
# SQL keyword, and the lines that continue that statement (a procedure body to its END;). Prose is left out.
_reverse_sql() {
  awk '
    /^[[:space:]]*\/\*/ { blk = 1 } blk { if ($0 ~ /\*\//) blk = 0; next }
    !/^--/ { next }
    { s = $0; sub(/^-- ?/, "", s) }
    !in_st && s !~ /^(SET|CALL|ALTER|CREATE|DROP|UPDATE|INSERT|DELETE|RENAME|TRUNCATE|REPLACE)[[:space:]]/ { next }
    { print s; in_st = 1
      if (s ~ /(^|[^A-Za-z_])BEGIN([^A-Za-z_]|$)/) depth++
      if (s ~ /^[[:space:]]*END[[:space:]]*(;|$)/) depth--
      if (depth <= 0 && s ~ /;[[:space:]]*$/) { in_st = 0; depth = 0 } }' "$1"
}

main() {
  bash "${here}/check.sh" "$repo" "$base" || { echo "Fix the rules above first." >&2; return 1; }
  local mb list db old new fwd rev lv
  mb="$(git -C "$repo" merge-base "$base" HEAD)"
  list="$( { git -C "$repo" diff --name-only --diff-filter=A "$mb" -- "$dbs"; git -C "$repo" ls-files --others --exclude-standard -- "$dbs"; } \
    | sed -nE "s#^${dbs}/([^/]+)/patches/.*#\1#p" | sort -u)"
  [ -n "$list" ] || { echo "No new migration against ${base}."; return 0; }
  # A fresh folder: a snapshot from an earlier run must not stand in for this one's.
  rm -rf "$out"; mkdir -p "$out"
  for db in $list; do
    old="$(git -C "$repo" show "${base}:${dbs}/${db}/target-patch.json" | jq -r .level)" new=$((old + 1))
    rev="$(ls "${repo}/${dbs}/${db}/patches/" | grep -E "^patch-0*${new}-0*${old}\.sql$")"
    lv="$(sql level "$db" 2>/dev/null || true)"
    echo "== ${db}: ${old} -> ${new} (the sandbox is at ${lv:-no schema})"
    # At the old level: the schema before, to compare the reverse with.
    [ "$lv" != "$old" ] || sql snapshot "$db" > "${out}/${db}-before.sql"
    (cd "$repo" && node packages/db-migrations/bin/patcher.mjs > "${out}/patcher-1.log" 2>&1) || { tail -20 "${out}/patcher-1.log"; echo "FAIL ${db}: the forward patch failed."; ok=0; continue; }
    [ "$(sql level "$db")" = "$new" ] || { echo "FAIL ${db}: after the patcher, the level is $(sql level "$db"), not ${new}."; ok=0; continue; }
    sql snapshot "$db" > "${out}/${db}-after.sql"
    _reverse_sql "${repo}/${dbs}/${db}/patches/${rev}" > "${out}/${db}-reverse.sql"
    sql exec "$db" "${out}/${db}-reverse.sql" || { echo "FAIL ${db}: the reverse patch failed. Its SQL, as run: ${out}/${db}-reverse.sql"; ok=0; continue; }
    [ "$(sql level "$db")" = "$old" ] || { echo "FAIL ${db}: after the reverse, the level is $(sql level "$db"), not ${old}."; ok=0; continue; }
    sql snapshot "$db" > "${out}/${db}-reversed.sql"
    if [ -f "${out}/${db}-before.sql" ]; then
      diff -u "${out}/${db}-before.sql" "${out}/${db}-reversed.sql" > "${out}/${db}-reverse.diff" \
        || { echo "FAIL ${db}: the reverse does not give back the old schema:"; head -40 "${out}/${db}-reverse.diff"; ok=0; continue; }
    else echo "NOTE ${db}: the sandbox was not at ${old} at the start, so the reverse is checked only by the forward again."; fi
    (cd "$repo" && node packages/db-migrations/bin/patcher.mjs > "${out}/patcher-2.log" 2>&1) || { tail -20 "${out}/patcher-2.log"; echo "FAIL ${db}: the forward after the reverse failed."; ok=0; continue; }
    sql snapshot "$db" > "${out}/${db}-again.sql"
    # Definitions only: rows the reverse deleted come back with new AUTO_INCREMENT ids.
    diff <(grep -v -- '-- checksum' "${out}/${db}-after.sql") <(grep -v -- '-- checksum' "${out}/${db}-again.sql") > /dev/null \
      || { echo "FAIL ${db}: the forward after the reverse gives another schema than the first forward."; ok=0; continue; }
    echo "PASS ${db}: forward, reverse to ${old}, forward again. The change, for the PR body:"
    local ch; ch="$(diff "${out}/${db}-reversed.sql" "${out}/${db}-again.sql" | grep -E '^[<>] ' | grep -v -- '-- checksum' || true)"
    # A data patch changes no definition: name the tables whose rows changed (dbMetadata always does).
    [ -n "$ch" ] || ch="  rows only, in: $(diff "${out}/${db}-reversed.sql" "${out}/${db}-again.sql" | sed -nE 's/^> -- checksum ([^ ]+) .*/\1/p' | grep -vx dbMetadata | paste -sd' ' - || true)"
    sed -e 's/^< /- /' -e 's/^> /+ /' <<< "$ch"
  done
  [ "$ok" = 1 ]
}
[ "${BASH_SOURCE[0]}" != "$0" ] || main
