// A team's Settings: read-only for a folder team or a viewer who is not an admin; the record editor for an admin.
import { useEffect, useRef, useState, type ReactNode } from 'react';
import { Terminal } from '../../charts';
import { stamp, usd } from '../../format';
import type { J } from '../../model/base';
import { APP_FAIL, rtSum, teamName } from '../../model/teams';
import { useApp } from '../../store';
import { Card, Kv, Tag } from '../../ui';
import { ItemForm, SlackSearch } from './ItemForm';
import { FXA_RO, minsSince, plural, repoShip, teamCap, teamTestState, teamTools, teamWho } from './lib';
import { Said } from './parts';
import {
  activateOnPass, arm, deleteTeam, editPpl, jsonAct, loadAudit, loadChans, loadNames, loadPpl, loadRecord, openForm, openJson, readTest, savePpl, setSecret, setStatus, startTest,
  personLabel, stopTest, toggleMore, useTs,
} from './state';

const FIREFOX_READ = 'Firefox: read; a change comes back as a diff, never a push';

function RunsOn({ t }: { t: J }) {
  if (t.android) return <Kv label="Every runner" value={`the fxa-dev-android image on GCE (nested KVM): FxA, Firefox with an artifact build, Fenix, an emulator and Nightly. ${FIREFOX_READ}`} />;
  return (
    <>
      <Kv label="Slack sessions" value={`the Firecracker snapshot, with the FxA stack running and Firefox at ~/firefox (an artifact build). On GCE (the fxa-dev image) when the snapshot host cannot start. ${FIREFOX_READ}`} />
      <Kv label="Pipeline runs, with a Jira queue" value="the fxa-dev image on GCE: FxA, no Firefox (the agent makes a sparse clone). A ticket that asks for Android gets the fxa-dev-android image." />
    </>
  );
}

// What a folder or env team gets, or a record team for a viewer who is not an admin.
function Info({ t, people }: { t: J; people?: boolean }) {
  const rec = !!t.access?.record, repos: J[] = t.repos ?? [];
  const where = t.access?.open === 'built-in' ? 'The operator changes the FxA team in profiles/fxa/ in the repo.' : rec ? 'A team admin changes this team. Ask the operator.'
    : `The operator changes this team in profiles/${t.profile}/ in the repo, and its access in the bot .env.`;
  return (
    <>
      <Card>
        <h2>Settings</h2>
        <Kv label="Who can start it" value={teamWho(t)} />
        {repos.length ? repos.map((r) => <Kv key={r.slug} label={r.slug} value={`${r.role}${r.role === 'work' ? ` · ${repoShip(r)[2]}` : ''}`} />) : <Kv label="Repos" value="none" na />}
        <Kv label="Tools" value={teamTools(t.mcp)} />
        <Kv label="Mode" value={t.read_only ? 'diffs only' : 'draft PRs'} />
        <p className="hint">{where}</p>
      </Card>
      {people && <People p={t.profile} open={t.access?.open === true} active={t.access?.status === 'active'} />}
      <Card><h2>Runs on</h2><RunsOn t={t} /></Card>
    </>
  );
}

// The test card: the state, the live log from the team-test frames, and the buttons for each state.
function TestCard({ t, rec }: { t: J; rec: J }) {
  const p = t.profile, test = useTs((s) => (s.test?.team === p ? s.test : null)), tact = useTs((s) => s.tact);
  const feed = useApp((s) => s.feeds[`team-test:${p}`] ?? null), live = useApp((s) => s.conn.mode === 'live');
  const [act, setAct] = useState(true), [, tick] = useState(0), btn = useRef<HTMLButtonElement>(null);
  // The frames are the newer data while the stream is open; the read is the start and the fallback.
  const x = (feed?.data as J) ?? test?.data ?? t.test, st = teamTestState(t, (feed?.data as J) ?? test?.data), active = rec.status === 'active';
  useEffect(() => {
    void readTest(p);
  }, [p]);
  useEffect(() => {
    if (st !== 'running') return;
    // Elapsed time each 10 s; while polling, the state is read again at the same time.
    const id = setInterval(() => { tick((n) => n + 1); if (!live) void readTest(p); }, 10000);
    return () => clearInterval(id);
  }, [st, live, p]);
  useEffect(() => {
    if (st === 'passed') void activateOnPass(p);
  }, [st, p]);
  // The banner's Test and activate: the focus goes to Test once the record is in the card.
  useEffect(() => {
    if (tact !== p || !btn.current) return;
    btn.current.focus();
    useTs.setState({ tact: '' });
  }, [tact, p]);
  const since = x?.started_at ? new Date(x.started_at * 1000).toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' }) : '';
  const mins = x?.started_at ? minsSince(x.started_at) : null;
  const lines: string[] = x?.lines ?? [];
  const go = (label: string, withAct: boolean) => (
    <div className="row">
      <button ref={btn} type="button" data-ttest disabled={test?.busy} onClick={() => void startTest(p, withAct ? act : !active)}>{label}</button>
      {withAct && <label className="hint"><input type="checkbox" checked={act} onChange={(e) => setAct(e.target.checked)} /> Activate when it passes</label>}
    </div>
  );
  const who = teamWho(t, rec);
  const [says, tag, body]: [ReactNode, ReactNode, ReactNode] = st === 'running' ? [
    `Running${since ? ` since ${since}` : ''}${mins != null ? `, for ${plural(mins, 'minute')}` : ''}. The first answer can take up to 20 minutes. You can leave this page.`,
    <Tag label="Running" tone="info" run live />,
    <>
      <div className="tlog"><Terminal title="The test log" lines={lines} state="running" /></div>
      <div className="row"><button type="button" disabled={test?.busy} onClick={() => void stopTest(p)}>Stop the test</button><span className="hint">It stops the runner the test booted. The team stays as it is.</span></div>
      <p className="hint">{!test?.activate ? 'It stays a draft when it passes.' : `${teamName(t)} turns on when it passes.`}</p>
    </>,
  ] : st === 'passed' && active ? [`Last test passed${x?.at ? ` ${new Date(x.at * 1000).toLocaleString('en-GB', { day: 'numeric', month: 'short', hour: '2-digit', minute: '2-digit' })}` : ''}. The team is active.`, <Tag label="Passed" tone="ok" />, go('Test again', false)]
    : st === 'passed' ? [who === 'Nobody' ? 'Passed. Activate it. Nobody can start it from Slack until you add people.' : `Passed. Activate it to let ${who.toLowerCase()} start it.`,
      <Tag label="Passed" tone="ok" />, <div className="row"><button ref={btn} type="button" onClick={() => void setStatus(p, 'active')}>Activate</button></div>]
    : st === 'failed' ? ['Failed. Read the log, change the setup, then test again.', <Tag label="Failed" tone="bad" />,
      <>{lines.length > 0 && <pre className="log" aria-label="The last lines of the test log">{lines.join('\n')}</pre>}{go(act ? 'Test and activate' : 'Test', true)}</>]
    : [`${active ? 'No test on record. ' : ''}A test boots one runner with this setup. The first answer can take up to 20 minutes.${!active && !act ? ' It stays a draft when it passes.' : ''}`, null, go(active || !act ? 'Test' : 'Test and activate', !active)];
  return (
    <Card>
      <div className="stack">
        <div className="ck">
          {(st === 'passed' || st === 'failed') && <span className={`num ${st === 'passed' ? 'ok' : 'warn'}`} aria-hidden="true">{st === 'passed' ? '✓' : '!'}</span>}
          <div className="who"><h3 className="nm">{active || !act ? 'Test' : 'Test and activate'}</h3><span className="says">{says}</span></div>
          {tag}
        </div>
        {body}
        <Said ok={test?.ok} msg={test?.msg} />
      </div>
    </Card>
  );
}

// The ways a session of a record team can start, each with its rule and its form.
function Inputs({ t, rec, f, admin }: { t: J; rec: J; f: J; admin: boolean }) {
  const p = t.profile, chans = useTs((s) => (s.chans && s.chans.team === p ? s.chans.channels : null)), secrets = useTs((s) => (s.rec && s.rec.name === p ? s.rec.secrets : null));
  const sum = useApp((s) => (admin ? s.teamsUi.summary.data : null)), list = useApp((s) => s.teamsUi.routines[p] as J);
  const a = rec.access ?? {}, j = rec.jira ?? {}, c = rec.caps ?? {}, draft = rec.status !== 'active';
  const ch: string[] = a.channels ?? [];
  useEffect(() => {
    if (ch.length) loadChans(p);
  }, [ch.length, p]);
  const row = (k: string, name: string, tg: ReactNode, lines: string[], b: ReactNode) => (
    <div key={k}>
      <div className="ck tin" data-tin={k}>
        <div className="who"><span className="nm">{name} {tg}</span>{lines.filter(Boolean).map((l, i) => <span key={i} className="says">{l}</span>)}</div>
        {admin && b}
      </div>
      {f?.item === k && <ItemForm t={t} rec={rec} f={f} />}
    </div>
  );
  const btn = (k: string, l: string) => <button type="button" className="linkbtn" data-tf={k} aria-label={`${l} ${k === 'access' ? 'Slack' : 'Jira queue'}`} disabled={!!f} onClick={() => openForm(p, k)}>{l}</button>;
  const go = <a className="lnk" href={`#teams/${p}/routines`}>Open Routines</a>;
  // The old access.users list and the people marked Can start.
  const n = new Set([...(a.users ?? []), ...(rec.people ?? []).filter((x: J) => x.start === true).map((x: J) => x.slack)]).size;
  const onTag = draft ? <Tag label="after the test" /> : <Tag label="on" tone="ok" />;
  const names = ch.map((id) => { const x = (chans ?? []).find((y: J) => y.id === id); return x ? `#${x.name}` : id; }).join(', ');
  const slack: [string, ReactNode] = a.open ? ['Anyone the bot allows can tag @FxAgent', onTag]
    : n ? [`${n} ${n === 1 ? 'person' : 'people'} can start it${ch.length ? ` · watches ${names}` : ''}`, onTag]
    : ch.length ? [`Nobody can start it from Slack · watches ${plural(ch.length, 'channel')}`, <Tag label="add people" tone="warn" />]
    : ['Nobody can start it from Slack', <Tag label="off" />];
  // The bot routes a key by the team's prefixes and its project, unless the team takes secret tickets.
  const keys = [...new Set([...(a.jira_prefixes ?? []), ...(j.project && !j.secret ? [j.project] : [])])];
  const cap = c.launches_per_day != null ? ` · at most ${c.launches_per_day} launches a day` : ' · at most 20 launches a day (default)';
  const login = secrets?.[rec.secrets?.jira] === 'present' ? 'present' : 'missing';
  const jira: [string, ReactNode] = !j.project ? ['Set a Jira project to take tickets from a queue', <Tag label="off" />] : !j.queue ? [`Off · project ${j.project}`, <Tag label="off" />]
    : [`${j.secret ? `Takes only ${j.project} secret tickets (a security level, or a security or hackerone label)` : `Takes ${j.project} tickets with the ai-fixme label, every 5 minutes on weekdays, hourly on weekends, 07:04 to 19:59 New York time`}${cap}`, <Tag label="on" tone="ok" />];
  // Routines and dependency PR fixes come from the routine summary (admins only); a dependency fix runs on pr-label.
  const rs: J[] | null = sum ? Object.values(sum.routines ?? {}).filter((x: J) => x.team === p) : null;
  const sched = (rs ?? []).filter((x) => x.on !== 'pr-label'), dep = (rs ?? []).filter((x) => x.on === 'pr-label');
  const on = sched.filter((x) => !x.paused).length, held = sched.length - on, nx = Math.min(...sched.map((x) => x.next ?? Infinity)), depOn = dep.filter((x) => !x.paused).length;
  const depL = Array.isArray(list) ? list.filter((r: J) => r.data?.on === 'pr-label' && !r.paused).map((r: J) => `On for ${r.data.pr?.repo ?? (r.data.repos ?? [])[0] ?? 'its repo'}, label ${r.data.pr?.label ?? 'agent-help'}`) : [];
  return (
    <div className="stack sm">
      {row('access', 'Slack', slack[1], [slack[0], keys.length ? `A message with ${keys.map((k) => `${k}-123`).join(' or ')} picks this team` : ''], btn('access', 'Change'))}
      {row('jira', 'Jira queue', jira[1], admin ? [jira[0], 'Its settings are in Jira pipeline, below'] : [jira[0], j.project ? `Jira login: ${rec.secrets?.jira ? login : 'the shared bot login'}` : '', j.queue && j.usage === false ? 'The merged comment shows no time, tokens or cost' : '',
        j.board ? `A merged ticket goes into the active sprint of board ${j.board}${j.sprint ? ` whose name ${/^\^[\w ]+$/.test(j.sprint.trim()) ? `starts with ${j.sprint.trim().slice(1)}` : `matches ${j.sprint.trim()}`}` : ''}` : ''], null)}
      {rs && row('routines', 'Routines', on ? <Tag label="on" tone="ok" /> : <Tag label="off" />,
        [sched.length ? `${[on || !held ? `${on} on a schedule` : '', held ? `${held} paused` : ''].filter(Boolean).join(', ')}${nx < Infinity ? ` · next run ${stamp(nx)}` : ''}` : 'Turns on when you add a routine'], go)}
      {rs && row('depfix', 'Dependency PRs', depOn ? <Tag label="on" tone="ok" /> : <Tag label="off" />, [depOn ? (depL.length ? depL.join('; ') : `${depOn} on`) : 'Turns on from Routines'], <a className="lnk" href={`#teams/${p}/routines`} aria-label="Open Routines for dependency PRs">Open Routines</a>)}
    </div>
  );
}

function More({ k, title, sub, children }: { k: string; title: string; sub: string; children: ReactNode }) {
  const open = useTs((s) => s.more.includes(k));
  return (
    <details className="card tmore-card" open={open} onToggle={(e) => { const o = (e.target as HTMLDetailsElement).open; if (o !== open) toggleMore(k, o); }}>
      <summary><h3 className="tsum">{title}</h3> <span className="hint"><span className="tdot" aria-hidden="true">· </span>{sub}</span></summary>
      <div className="stack sm tmore">{children}</div>
    </details>
  );
}

// History: the audit as a timeline, newest first, with the generation and the test pass.
function History({ p, tested }: { p: string; tested: unknown }) {
  const open = useTs((s) => s.more.includes('history')), audit = useTs((s) => (s.audit?.team === p ? s.audit : null));
  const changed = useApp((s) => (s as { live?: { changed: Record<string, number> } }).live?.changed[`team_audit:${p}`] ?? 0);
  useEffect(() => {
    if (open) void loadAudit(p);
  }, [open, p, changed]);
  if (!audit) return <p className="empty">loading…</p>;
  if (audit.err) return <p className="unknown">{audit.err}</p>;
  if (!audit.rows.length) return <p className="na">No changes yet.</p>;
  return (
    <ol className="ttimeline" aria-label="Changes, newest first">
      {audit.rows.map((r, i) => (
        <li key={i}>
          <span className="when">{stamp(r.at)}</span>
          <span><b>{r.action}</b> by {String(r.actor ?? '').split('@')[0]}{r.changed ? `: ${r.changed}` : ''}</span>
          {r.new_gen != null && <span className="mono hint">generation {r.new_gen}</span>}
          {tested != null && String(r.new_gen) === String(tested) && <Tag label="test passed here" tone="ok" />}
        </li>
      ))}
    </ol>
  );
}

function Danger({ t, active }: { t: J; active: boolean }) {
  const p = t.profile, a = useTs((s) => s.arm), r = useApp((s) => rtSum(s, p));
  const off = a === `${p}:disabled`, del = a === `${p}:delete`, blur = (k: string) => () => { if (useTs.getState().arm === `${p}:${k}`) arm(''); };
  return (
    <Card flat>
      <div className="stack sm">
        <h3>{active ? 'Turn off or delete' : 'Delete this team'}</h3>
        <p className="hint">{active ? 'Turn off stops new Slack sessions, the Jira queue, routines and dependency PR fixes. To turn it on again you need a new test. ' : ''}Delete is refused while a session of the team can resume, and it also deletes the team's routines{r ? ` (${r.routines})` : ''}. You cannot undo it.</p>
        <div className="row">
          {active && <button type="button" onClick={() => void setStatus(p, 'disabled')} onBlur={blur('disabled')}>{off ? 'Turn off: click again' : 'Turn off'}</button>}
          <button type="button" onClick={() => void deleteTeam(p)} onBlur={blur('delete')}>{del ? `Delete ${teamName(t)}: click again` : `Delete ${teamName(t)}`}</button>
        </div>
      </div>
    </Card>
  );
}

function Json({ p }: { p: string }) {
  const e = useTs((s) => (s.json?.name === p ? s.json : null));
  if (!e) return <div className="row"><button type="button" onClick={() => openJson(p)}>Load the record</button></div>;
  return (
    <div className="stack sm">
      <p className="hint">Every field at once. Each field also has its own form above. Save checks the generation you loaded.</p>
      <textarea className="team-json mono input" rows={22} spellCheck={false} aria-label="Team record JSON" value={e.text}
        onChange={(x) => useTs.setState({ json: { ...e, text: x.target.value } })} />
      <div className="row"><button type="button" onClick={() => void jsonAct('validate')}>Validate</button><button type="button" onClick={() => void jsonAct('save')}>Save</button></div>
      {e.msg && <p className={e.ok ? 'empty prewrap' : 'unknown prewrap'}>{e.msg}</p>}
    </div>
  );
}

function SecretRow({ p, s, st }: { p: string; s: string; st: string }) {
  const [v, setV] = useState('');
  return (
    <div className="row">
      <span className="mono">{s}</span><Tag label={st} tone={st === 'present' ? undefined : 'warn'} />
      <input type="password" className="input short" autoComplete="off" placeholder="new value" aria-label={`New value for ${s}`} value={v} onChange={(e) => setV(e.target.value)} />
      <button type="button" onClick={() => void setSecret(p, s, v).then((ok) => ok && setV(''))}>Set</button>
    </div>
  );
}

// The record editor of a team admin: each item has its own form, and the server stays the judge.
function Setup({ t }: { t: J }) {
  const p = t.profile, R = useTs((s) => (s.rec?.name === p ? s.rec : null)), loading = useTs((s) => s.loading === p);
  const f = useTs((s) => (s.form?.team === p ? s.form : null)), msg = useTs((s) => (s.msg?.team === p ? s.msg : null));
  useEffect(() => {
    if (!R && !loading) void loadRecord(p);
  }, [R, loading, p]);
  if (!R) return <Card><p className="empty">loading the record…</p></Card>;
  if (!R.ok || !R.rec) return <Card><p className="unknown">The record did not load: {R.msg || 'no answer'}</p><div className="row"><button type="button" onClick={() => void loadRecord(p)}>Load the record</button></div></Card>;
  const rec = R.rec, active = rec.status === 'active', fx = p === 'fxa', ro = (k: string) => fx && FXA_RO.includes(k);
  const cli = <span className="hint">The operator changes this with the CLI</span>;
  const btn = (k: string, l: string, link = false, what = '') => (ro(k) ? cli : <button type="button" className={link ? 'linkbtn' : undefined} data-tf={k} aria-label={what ? `${l} ${what}` : undefined} disabled={!!f} title={f ? 'Close the open form first' : undefined} onClick={() => openForm(p, k)}>{l}</button>);
  const rowv = (k: string, l: string, v: ReactNode, b: string) => (
    <>
      <div className="kv"><span>{l}</span><span>{v}{ro(k) ? null : <><span className="tdot" aria-hidden="true"> · </span>{btn(k, b, true, l.toLowerCase())}</>}</span></div>
      {f?.item === k && <ItemForm t={t} rec={rec} f={f} />}
    </>
  );
  // The repos of the record, with the GitHub App state from the feed (a new draft has none yet).
  const fr = new Map<string, J>((t.repos ?? []).map((r: J) => [String(r.slug).toLowerCase(), r])), rs: J[] = rec.repos ?? [];
  const miss = rs.filter((r) => { const x = fr.get(String(r.slug).toLowerCase()); return r.role === 'work' && x && !x.write && x.why !== APP_FAIL; });
  const c = rec.caps ?? {}, sec = Object.entries(R.secrets ?? {}), goal = String(rec.prompts?.goal_md ?? '').trim();
  const egA: string[] = rec.egress?.approved ?? [], egAsk = (rec.egress?.requested ?? []).filter((h: string) => !egA.includes(h)).length;
  const prs = rec.pr ?? {}, rounds = prs.review_rounds ?? 2, jr = rec.jira ?? {};
  return (
    <div className="stack lg">
      <Said ok={msg?.ok} msg={msg?.msg} />
      <Card>
        <div className="stack">
          <div className="ck">
            <span className={`num ${miss.length ? 'warn' : 'ok'}`} aria-hidden="true">{miss.length ? '!' : '✓'}</span>
            <div className="who">
              <h3 className="nm">Repo{rs.length === 1 ? '' : 's'}</h3>
              <span className="says">
                {rs.length === 1 ? <span className="mono">{rs[0].slug}</span> : `${rs.length} repos`}
                {miss.length ? <> · the GitHub App is missing on <span className="mono">{miss.map((r) => r.slug).join(', ')}</span></> : fr.size ? ' · the GitHub App is installed' : ''}
                {` · ${rec.stack?.kind === 'fxa' ? 'the FxA stack' : 'no FxA stack'}`}
              </span>
              {ro('repos') && <span className="hint">The operator changes the repos with the CLI.</span>}
            </div>
            {f?.item !== 'repos' && !ro('repos') && btn('repos', 'Change', true)}
          </div>
          {rs.length > 1 && f?.item !== 'repos' && (
            <details className="trepos">
              <summary className="hint">Show the {rs.length} repos</summary>
              <ul className="hint">{rs.map((r) => <li key={r.slug}><span className="mono">{r.slug}</span> · {r.role}</li>)}</ul>
            </details>
          )}
          {miss.length > 0 && f?.item !== 'repos' && <div className="alert warn"><span className="what wrap">An org owner installs the fxagent-app GitHub App on {miss.map((r) => r.slug).join(', ')}. Until then, its work ships as a diff.</span></div>}
          {f?.item === 'repos' && <ItemForm t={t} rec={rec} f={f} />}
        </div>
      </Card>
      <TestCard t={t} rec={rec} />
      <Card>
        <div className="stack sm">
          <h3>How work reaches this team</h3>
          <p className="hint">The ways a session can start. Each one has its own rule.</p>
          <Inputs t={t} rec={rec} f={f} admin />
          <p className="hint">{active ? '' : 'Every input stops while the team is not active. '}{c.usd_per_day != null || c.usd_per_month != null ? 'Every input counts against the spend cap below.' : ''}</p>
        </div>
      </Card>
      <Card flat>
        <div className="stack sm">
          <h3>Budget</h3>
          {rowv('caps', 'Spend cap', [c.usd_per_day != null ? `${usd(c.usd_per_day)} a day` : '', c.usd_per_month != null ? `${usd(c.usd_per_month)} a month` : ''].filter(Boolean).join(', ') || 'No spend cap', 'Change')}
          <p className="hint">{c.runners != null ? `At most ${c.runners} runners at once.` : 'Runners at once: the bot default.'}</p>
        </div>
      </Card>
      <Card flat>
        <div className="stack sm">
          <h3>Jira pipeline</h3>
          <p className="hint">How the team's ai-fixme tickets become PRs. Each group has its own form.</p>
          {rowv('jira', 'Queue', !jr.project ? 'Not set up' : !jr.queue ? `Off, project ${jr.project}` : `${jr.project} tickets with the ai-fixme label${jr.secret ? ', secret tickets only' : ''}`, jr.project ? 'Change' : 'Set up')}
          {rowv('runs', 'Runs', `At most ${c.launches_per_day ?? 20} launches a day, ${c.run_minutes ?? 90} minutes for a run, stalled after ${c.stall_minutes ?? 20} minutes`, 'Change')}
          {rowv('merge', 'After the merge', `Status ${jr.done_status ?? 'Done'}${jr.board ? `, into the active sprint of board ${jr.board}` : ''}, ${jr.usage === false ? 'no cost in the comment' : 'cost in the comment'}`, 'Change')}
          {rowv('pr', 'Pull requests', prs.open === false ? 'Diffs only' : (
            <span className="tlines">
              <span>Draft PRs{fx ? ', reviewers fxa-devs (built in)' : (prs.reviewers ?? []).length ? `, reviewers ${prs.reviewers.join(', ')}` : ''}</span>
              <span>{plural(rounds, 'automatic review round')}, {plural(prs.admin_review_rounds ?? 10, 'round')} for team admins, waits {prs.review_quiet_minutes ?? 15} min for a reviewer</span>
              <span>Labels {['auto', ...(prs.labels ?? [])].join(', ')}{(prs.infra_checks ?? []).length ? ` · ${plural(prs.infra_checks.length, 'CI infra rule')}` : ''}{prs.squash_rebase ? ' · one commit after a rebase' : ''}</span>
            </span>), 'Change')}
        </div>
      </Card>
      <People p={p} open={rec.access?.open === true} active={active} />
      <More k="about" title="About the team" sub="the name shown and what it works on">
        {rowv('name', 'Name shown', rec.label || teamCap(p), 'Change')}
        {rowv('goal', 'What it works on', fx ? "FxA's built-in goal" : goal ? `${goal.slice(0, 80)}${goal.length > 80 ? '…' : ''}` : 'not set', 'Change')}

      </More>
      <More k="runs" title="How it runs" sub={fx ? 'the operator changes these with the CLI' : 'a change needs a new test'}>
        {rowv('tools', 'Tools', ((s) => s.charAt(0).toUpperCase() + s.slice(1))(teamTools(rec.mcp)), 'Change')}
        {rowv('skills', 'Skills', (rec.skills ?? []).length ? rec.skills.join(', ') : 'The base skills only', 'Change')}
        {rowv('runner', 'Runner', `${rec.stack?.kind === 'fxa' ? `FxA stack from ${rec.stack.repo ?? 'mozilla/fxa'}` : 'No stack'}, ${rec.runner?.backend === 'firecracker' ? 'Firecracker' : 'GCE VM'}${rec.runner?.android ? ', Android' : ''}`, 'Change')}
        {rowv('egress', 'Network', `${plural(egA.length, 'approved host')}${egAsk ? `, ${egAsk} asked for` : ''}`, 'Change')}
        {rowv('boot', 'Boot script', rec.boot?.script ? `boot/${rec.boot.script}.sh` : 'None', 'Change')}
        {rowv('secrets', 'Secrets', sec.length ? `${sec.length} named` : 'None', 'Change names')}
        {sec.length > 0 && <>{sec.map(([s, st]) => <SecretRow key={s} p={p} s={s} st={st} />)}<p className="hint">A value is stored in Secret Manager and never shown again.</p></>}
      </More>
      <More k="json" title="Edit the record as JSON" sub="every field at once, for an expert"><Json p={p} /></More>
      <More k="history" title="History" sub="every change, newest first"><History p={p} tested={R.tested} /></More>
      {!fx && <Danger t={t} active={active} />}
    </div>
  );
}

// The team's people, one list: email, Slack user, GitHub username, and the roles admin, start and pr. That team's admins only.
const ROLES: [string, string][] = [['admin', 'Team admin'], ['start', 'Can start'], ['pr', 'Can open PRs']];
export function People({ p, open, active = true }: { p: string; open?: boolean; active?: boolean }) {
  const P = useTs((s) => (s.ppl?.team === p ? s.ppl : null)), names = useTs((s) => s.names);
  const tb = useRef<HTMLTableSectionElement>(null);
  useEffect(() => {
    void loadPpl(p);
  }, [p]);
  useEffect(() => {
    if (P?.rows) loadNames(P.rows.map((r) => String(r.slack ?? '')).filter(Boolean));
  }, [P?.rows]);
  // A team open to everyone has no start list, so its column hides.
  const roles = ROLES.filter(([k]) => !(open && k === 'start'));
  const admins = P ? P.rows.filter((r) => r.admin).length : 0, n = P ? P.rows.filter((r) => r.email || r.slack).length : 0;
  const sub = !P ? 'loading…' : P.failed ? '? people' : `${n} ${n === 1 ? 'person' : 'people'}, ${plural(admins, 'team admin')}`;
  if (!P) return <More k="people" title="People" sub={sub}><p className="empty">loading…</p></More>;
  if (P.failed) return <More k="people" title="People" sub={sub}><p className="hint">The people list did not load{P.msg ? `: ${P.msg}` : ''}. <button type="button" className="linkbtn" onClick={() => void loadPpl(p)}>Retry</button></p></More>;
  const dirty = JSON.stringify(P.rows) !== P.base;
  const loaded = new Set((JSON.parse(P.base) as J[]).map((r) => String(r.email ?? '')));
  const setRow = (i: number, x: J) => editPpl((rs) => rs.map((r, j) => (j === i ? { ...r, ...x } : r)));
  return (
    <More k="people" title="People" sub={sub}>
      <div className="stack sm" data-people>
        <p className="hint">
          A ticked box needs a Slack user. Save finds it from the email.
          {open ? (active ? ' Anyone the bot allows can start this team, so there is no start list.' : ' Anyone the bot allows can start it after the test passes.') : ''}{P.canAdmin ? '' : ' Only a dashboard admin changes the ticks.'}
        </p>
        {P.rows.length > 0 && (
          <div className="tppl-box"><table className="ttable tppl">
            <thead><tr><th scope="col">Email</th><th scope="col">Slack user</th><th scope="col" title="The pipeline knows a team admin's GitHub comments by this name">GitHub username</th>{roles.map(([k, w]) => <th key={k} scope="col">{w}</th>)}<th scope="col"><span className="vh">Remove</span></th></tr></thead>
            <tbody ref={tb}>
              {P.rows.map((r, i) => {
                const who = r.email || personLabel(names, String(r.slack ?? '')) || `person ${i + 1}`;
                return (
                  <tr key={i}>
                    <td data-l="Email">{r.email || !r.slack
                      ? <input className="input mono" value={r.email ?? ''} aria-label={`Email of ${who}`} placeholder="name@example.com" onChange={(e) => setRow(i, { email: e.target.value, slack: undefined })} />
                      : <span className="na">no email</span>}</td>
                    <td data-l="Slack user">{r.slack ? personLabel(names, r.slack) : <span className="na">{r.email && loaded.has(r.email) ? 'no Slack user has this email' : 'found on save'}</span>}</td>
                    <td data-l="GitHub username"><input className="input" value={r.github ?? ''} aria-label={`GitHub username of ${who}`} placeholder="login" onChange={(e) => setRow(i, { github: e.target.value })} /></td>
                    {roles.map(([k, w]) => (
                      <td key={k} className="trole"><label className="tcheck"><input type="checkbox" checked={!!r[k]} disabled={!P.canAdmin} onChange={(e) => setRow(i, { [k]: e.target.checked || undefined })} /><span className="trl">{w}</span><span className="vh">: {who}</span></label></td>
                    ))}
                    <td><button type="button" className="linkbtn" aria-label={`Remove ${who}`} onClick={() => editPpl((rs) => rs.filter((_, j) => j !== i))}>Remove</button></td>
                  </tr>
                );
              })}
            </tbody>
          </table></div>
        )}
        {!P.rows.length && P.ok && <p className="hint">Nobody yet.</p>}
        <SlackSearch target="ppl" have={P.rows.map((r) => String(r.slack ?? ''))}
          onAdd={(x) => editPpl((rs) => (rs.some((r) => r.email && r.email === x.email) ? rs : [...rs, { email: x.email ?? '', slack: x.id, github: '' }]))} />
        <button type="button" className="linkbtn tadd" onClick={() => { editPpl((rs) => [...rs, { email: '', github: '' }]); setTimeout(() => tb.current?.querySelector<HTMLInputElement>('tr:last-child input')?.focus(), 0); }}>Add by email</button>
        <div className="row tsave">
          <span className="hint">{dirty ? 'Not saved' : 'No changes'}</span>
          <button type="button" disabled={P.busy || !dirty} onClick={() => void savePpl()}>Save changes</button>
        </div>
        <Said ok={P.ok} msg={P.msg} />
        {P.notes.length > 0 && <ul className="hint">{P.notes.map((n) => <li key={n.email}><span className="mono">{n.email}</span>: {n.why}</li>)}</ul>}
      </div>
    </More>
  );
}

export function Settings({ t }: { t: J }) {
  const admin = useApp((s) => s.viewer.admin), mine = useApp((s) => s.viewer.teams.includes(t.profile));
  return t.access?.record && admin ? <Setup t={t} /> : <Info t={t} people={!!t.access?.record && mine} />;
}
