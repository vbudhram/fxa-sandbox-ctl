#!/usr/bin/env bash
# Offline check for check.sh and the reverse extractor in roundtrip.sh, on a scratch repo shaped like FxA's.
#   bash skills/fxa-db-migration/check.check.sh
set -u
fail=0 here="$(cd "$(dirname "$0")" && pwd)"
check() { if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else printf 'FAIL %s: want [%s] got [%s]\n' "$1" "$2" "$3"; fail=1; fi; }
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
r="$tmp/repo" d="$tmp/repo/packages/db-migrations/databases"
mkdir -p "$d/fxa/patches" "$d/fxa_oauth/patches"
echo '{ "level": 204 }' > "$d/fxa/target-patch.json"; echo '{"level":40}' > "$d/fxa_oauth/target-patch.json"
printf "CALL assertPatchLevel('203');\nALTER TABLE a ADD COLUMN b INT;\nUPDATE dbMetadata SET value = '204' WHERE name = 'schema-patch-level';\n" > "$d/fxa/patches/patch-203-204.sql"
printf -- "-- UPDATE dbMetadata SET value = '203' WHERE name = 'schema-patch-level';\n" > "$d/fxa/patches/patch-204-203.sql"
printf "ALTER TABLE t ADD COLUMN x INT;\nUPDATE dbMetadata SET value = '40' WHERE name = 'schema-patch-level';\n" > "$d/fxa_oauth/patches/patch-039-040.sql"
printf -- "-- UPDATE dbMetadata SET value = '39' WHERE name = 'schema-patch-level';\n" > "$d/fxa_oauth/patches/patch-040-039.sql"
git -C "$r" init -q && git -C "$r" add -A && git -C "$r" -c user.name=t -c user.email=t@example.com commit -qm base && git -C "$r" tag base
reset() { git -C "$r" reset -q --hard base; git -C "$r" clean -qfd; }
run() { bash "$here/check.sh" "$r" base; }

check "no migration: silent, and passes" "|0" "$(run)|$?"

good_fxa() {
  echo '{ "level": 205 }' > "$d/fxa/target-patch.json"
  printf "/* MPL */\nSET NAMES utf8mb4 COLLATE utf8mb4_bin;\n\nCALL assertPatchLevel('204');\n\nALTER TABLE c ADD COLUMN d INT; -- why\n\nUPDATE dbMetadata SET value = '205' WHERE name = 'schema-patch-level';\n" > "$d/fxa/patches/patch-204-205.sql"
  printf -- "/* MPL\n   header */\n-- SET NAMES utf8mb4 COLLATE utf8mb4_bin;\n--\n-- CALL assertPatchLevel('205');\n-- -- Prose about the reverse.\n-- ALTER TABLE c DROP COLUMN d;\n--\n-- UPDATE dbMetadata SET value = '204' WHERE name = 'schema-patch-level';\n" > "$d/fxa/patches/patch-205-204.sql"
}
good_fxa
check "a pair that follows fxa's pattern, untracked: passes" "|0" "$(run)|$?"
git -C "$r" add -A; git -C "$r" -c user.name=t -c user.email=t@example.com commit -qm m
check "the same pair, committed: passes" "|0" "$(run)|$?"

reset; good_fxa; echo '-- edit' >> "$d/fxa/patches/patch-203-204.sql"
check "an edit to a published patch is refused" "1|1" "$(run | grep -c 'patch-203-204.sql is a published patch')|$(run >/dev/null; echo $?)"
reset; git -C "$r" rm -q "$d/fxa/patches/patch-204-203.sql"
check "a deleted published patch is refused" "1" "$(run | grep -c 'patch-204-203.sql is a published patch')"

reset; good_fxa; echo '{ "level": 206 }' > "$d/fxa/target-patch.json"
check "a target two past base is refused, with the level it must be" "1" "$(run | grep -c 'it must be 205')"
reset; good_fxa; rm "$d/fxa/patches/patch-205-204.sql"
check "a forward with no reverse is refused" "1" "$(run | grep -c 'add exactly patch-204-205.sql and patch-205-204.sql')"
reset; good_fxa; sed -i.b '/UPDATE dbMetadata/d' "$d/fxa/patches/patch-204-205.sql"; rm -f "$d"/fxa/patches/*.b
check "a forward that does not end with the level update is refused" "1" "$(run | grep -c "must end with: UPDATE dbMetadata SET value = '205'")"
reset; good_fxa; sed -i.b '/assertPatchLevel/d' "$d/fxa/patches/patch-204-205.sql"; rm -f "$d"/fxa/patches/*.b
check "fxa's forward needs assertPatchLevel, as its last patch has" "1" "$(run | grep -c "start with CALL assertPatchLevel('204')")"
reset; good_fxa; printf 'ALTER TABLE c DROP COLUMN d;\n' >> "$d/fxa/patches/patch-205-204.sql"
check "a reverse with live SQL is refused" "1" "$(run | grep -c 'must be all comments')"

reset; echo '{"level":41}' > "$d/fxa_oauth/target-patch.json"
printf "ALTER TABLE t ADD COLUMN y INT;\nUPDATE dbMetadata SET value = '41' WHERE name = 'schema-patch-level';\n" > "$d/fxa_oauth/patches/patch-040-041.sql"
printf -- "-- Reverse of patch-040-041. Prose with one dash pair.\n\n-- ALTER TABLE t DROP COLUMN y;\n\n-- UPDATE dbMetadata SET value = '40' WHERE name = 'schema-patch-level';\n" > "$d/fxa_oauth/patches/patch-041-040.sql"
check "fxa_oauth: 3-digit names, no assertPatchLevel needed: passes" "|0" "$(run)|$?"
mkdir -p "$d/newdb/patches"; echo '{"level":1}' > "$d/newdb/target-patch.json"
check "a new database needs a person" "1" "$(run | grep -c 'newdb is not on base')"

# The host's guard runs this check on the slot, with the slot's admin dir.
eval "$(sed -n '/^_finish_check_migrations() {/,/^}/p' "$here/../../lib/finish.sh")"
SANDBOX_ROOT="$here/../.."; worktree_git_ok() { echo "$1/.git"; }
reset; git -C "$r" update-ref refs/remotes/origin/main base
good_fxa; check "the host guard passes a good pair" "0" "$(_finish_check_migrations "$r" 2>/dev/null; echo $?)"
echo '-- edit' >> "$d/fxa/patches/patch-203-204.sql"
check "the host guard refuses an edit to a published patch, and says why" "1|1" \
  "$(_finish_check_migrations "$r" 2>&1 | grep -c 'is a published patch')|$(_finish_check_migrations "$r" 2>/dev/null; echo $?)"
check "a repo with no db-migrations: the guard is silent" "0|" "$(_finish_check_migrations "$tmp" 2>&1; echo $?)|"
reset

# The reverse extractor: the commented SQL only, prose and the header left out.
eval "$(sed -n '/^_reverse_sql() {/,/^}/p' "$here/roundtrip.sh")"
check "the reverse's SQL, without prose, from fxa's form" \
  "SET NAMES utf8mb4 COLLATE utf8mb4_bin;|CALL assertPatchLevel('205');|ALTER TABLE c DROP COLUMN d;|UPDATE dbMetadata SET value = '204' WHERE name = 'schema-patch-level';" \
  "$(reset; good_fxa; _reverse_sql "$d/fxa/patches/patch-205-204.sql" | paste -sd'|' -)"
check "the reverse's SQL, from fxa_oauth's one-dash prose" \
  "ALTER TABLE t DROP COLUMN y;|UPDATE dbMetadata SET value = '40' WHERE name = 'schema-patch-level';" \
  "$(printf -- "-- Reverse of patch-040-041. Prose with one dash pair.\n\n-- ALTER TABLE t DROP COLUMN y;\n\n-- UPDATE dbMetadata SET value = '40' WHERE name = 'schema-patch-level';\n" > "$tmp/oauth.sql"; _reverse_sql "$tmp/oauth.sql" | paste -sd'|' -)"
printf -- "-- Dropping the column discards rows.\n-- CREATE PROCEDURE p()\n-- BEGIN\n--   UPDATE x SET y = 1;\n--   SELECT 1;\n-- END;\n-- UPDATE dbMetadata SET value = '3' WHERE name = 'schema-patch-level';\n" > "$tmp/proc.sql"
check "a procedure body stays whole, and prose that starts like a keyword is left out" \
  "CREATE PROCEDURE p()|BEGIN|  UPDATE x SET y = 1;|  SELECT 1;|END;|UPDATE dbMetadata SET value = '3' WHERE name = 'schema-patch-level';" \
  "$(_reverse_sql "$tmp/proc.sql" | paste -sd'|' -)"
exit "$fail"
