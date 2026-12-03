// run-sql.mjs <repo> level|snapshot|exec <db> [file]   The round trip's MySQL calls, with the patcher's settings
// (<PREFIX>_MYSQL_HOST, _PORT, _USERNAME, _PASSWORD; root on localhost by default) and the repo's mysql2.
import { createRequire } from 'module';
import fs from 'fs';
const [repo, mode, db, file] = process.argv.slice(2);
const mysql = createRequire(`${repo}/packages/db-migrations/package.json`)('mysql2/promise');
const p = { fxa: 'AUTH', fxa_oauth: 'OAUTH', fxa_profile: 'PROFILE', pushbox: 'PUSHBOX' }[db];
if (!p) { console.error(`unknown database ${db}`); process.exit(2); }
const e = (k, d) => process.env[`${p}_MYSQL_${k}`] ?? d;
const c = await mysql.createConnection({ host: e('HOST', 'localhost'), port: Number(e('PORT', 3306)), user: e('USERNAME', 'root'),
  password: e('PASSWORD', ''), database: db, multipleStatements: true });
try {
  if (mode === 'level') {
    const [r] = await c.query("SELECT value FROM dbMetadata WHERE name = 'schema-patch-level'");
    console.log(r[0]?.value ?? '');
  } else if (mode === 'exec') {
    await c.query(fs.readFileSync(file, 'utf8'));
  } else if (mode === 'snapshot') {
    // Each table's definition and checksum, then each routine and trigger: what a patch can change.
    const [tables] = await c.query("SHOW FULL TABLES WHERE Table_type = 'BASE TABLE'");
    for (const t of tables.map((r) => Object.values(r)[0]).sort()) {
      const [[d]] = await c.query(`SHOW CREATE TABLE \`${t}\``);
      const [[s]] = await c.query(`CHECKSUM TABLE \`${t}\``);
      console.log(`${d['Create Table'].replace(/ AUTO_INCREMENT=\d+/, '')};\n-- checksum ${t} ${s.Checksum}`);
    }
    for (const kind of ['PROCEDURE', 'FUNCTION']) {
      const [rs] = await c.query(`SHOW ${kind} STATUS WHERE Db = ?`, [db]);
      for (const n of rs.map((r) => r.Name).sort()) {
        const [[d]] = await c.query(`SHOW CREATE ${kind} \`${n}\``);
        console.log(`${d[`Create ${kind[0]}${kind.slice(1).toLowerCase()}`]};`);
      }
    }
    const [tr] = await c.query('SHOW TRIGGERS');
    for (const t of tr.map((r) => `TRIGGER ${r.Trigger} ${r.Timing} ${r.Event} ON ${r.Table}: ${r.Statement}`).sort()) console.log(t);
  } else { console.error(`unknown mode ${mode}`); process.exit(2); }
} finally { await c.end(); }
