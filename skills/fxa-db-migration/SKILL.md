---
name: fxa-db-migration
description: Use inside the FxA sandbox when the change adds a DB migration under packages/db-migrations (a new patch for fxa, fxa_oauth, fxa_profile or pushbox). Writes the patch pair the way the repo's own patches are written, proves forward, reverse and forward again on the VM's MySQL, and gives the PR body its migration section.
---

# Add a DB migration

Production runs each migration by hand, and the host refuses a push that breaks the rules below
(`check.sh`). The review is about the SQL, so the patch must look like the patches around it.

## Write the patch pair

1. Read the database's last two patch pairs on `origin/main` (`packages/db-migrations/databases/<db>/patches/`)
   and the README in `databases/`. Copy their form: the header, `SET NAMES`, comments, `ALGORITHM` clauses.
2. With `N` the level in `<db>/target-patch.json` on `origin/main`, add exactly two files, with the same
   zero padding as the names around them (`patch-039-040.sql`, `patch-204-205.sql`):
   - `patch-N-(N+1).sql`, the forward patch. When the patch before it starts with
     `CALL assertPatchLevel('N');`, so does this one. It ends with
     `UPDATE dbMetadata SET value = 'N+1' WHERE name = 'schema-patch-level';`
   - `patch-(N+1)-N.sql`, the reverse: the same steps undone in reverse order, every line commented out with
     `-- `, ending with the commented `-- UPDATE dbMetadata SET value = 'N' ...`. Write prose in it as
     `-- -- text`, so the round trip can tell prose from SQL.
3. Set `target-patch.json` to `N+1`. Never edit or delete a published patch: add a new one.
4. A new version of a stored procedure keeps the old one; the next patch drops it (the README says why).
   Prefer a change that the running release tolerates: add a nullable column, not a rename. Say in the
   forward patch's comment why the change is safe for rows that production already has.

## Prove it

```bash
bash ~/.claude/skills/fxa-db-migration/roundtrip.sh /workspace origin/main
```

It checks the rules, runs the patcher forward, applies the reverse's SQL, checks that the schema and
the rows are back to where they started, then runs the forward again. Each failure says which step.
On a failure in the reverse, read the SQL it ran: `/tmp/fxa-db-migration/<db>-reverse.sql`.
After it passes, run the integration specs that use the changed tables (`/fxa-verify`).

## The PR body

Add a section `## Migration`:
- the database, `N -> N+1`, and the change that `roundtrip.sh` printed;
- the forward SQL that ops run in production, in a fenced block;
- whether production has rows the patch reads or changes, and how long it locks the table;
- `roundtrip.sh: PASS`, with the line for each database.
