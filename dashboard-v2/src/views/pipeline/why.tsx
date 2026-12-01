// What happened to a failed run: who is at fault, the next step, the timeline and the evidence, and a relaunch
// of the same round. A team admin's view: the launch log names hosts and paths.
import { useEffect, useState } from 'react';
import type { J } from '../../model/base';
import { getJson, postJson } from '../../live/api';
import { Card } from '../../ui';
import { cx } from '../../ui/tone';
import { whyCause } from './data';

const WHO = { runner: 'Runner fault, not the ticket', ticket: 'The ticket', unknown: 'Cause not known' };

export function WhatHappened({ team, k }: { team: string; k: string }) {
  const base = `/api/teams/${encodeURIComponent(team)}/pipeline/${encodeURIComponent(k)}`;
  const [w, setW] = useState<J | null>(null), [err, setErr] = useState('');
  const [arm, setArm] = useState(false), [busy, setBusy] = useState(false), [said, setSaid] = useState<[string, boolean] | null>(null);
  useEffect(() => {
    let live = true;
    void getJson<J>(`${base}/why`).then((g) => { if (live) { if ('data' in g) setW(g.data); else setErr(g.error); } });
    return () => { live = false; };
  }, [base]);
  if (err) return <Card flat sm className="blk why"><h3>What happened</h3><p>Could not read it: {err}</p></Card>;
  if (!w) return <Card flat sm className="blk why"><h3>What happened</h3><p>Reading the run…</p></Card>;
  const c = whyCause(w), l = w.last_launch;
  const go = async () => {
    if (!arm) { setArm(true); setSaid([`Relaunch ${k}? Click again. It runs the same round on ${l?.slot}, with the same context and tooling rules.`, true]); return; }
    setArm(false); setBusy(true);
    const g = await postJson(`${base}/relaunch`, {});
    setBusy(false);
    setSaid('data' in g ? [`Relaunched ${k}. Its row shows the new run in a minute.`, true] : [g.error.replace(/^ERROR: /, ''), false]);
  };
  const facts = [w.kind && `${w.kind} round`, l?.slot && `on ${l.slot}`, `fix attempts ${w.attempts ?? 0}`].filter(Boolean).join(' · ');
  const ev = [...(w.errors ?? []), ...(w.result?.text ? [`Agent's last result (${w.result.turns ?? '?'} turns): ${w.result.text}`] : [])];
  return (
    <Card flat sm tone="bad" label="failed" className="blk why">
      <h3>What happened</h3>
      <p data-who={c.who}><strong>{WHO[c.who]}.</strong> {c.head}</p>
      {c.next && <p className="next">Next: {c.next}</p>}
      <p className="facts">{facts}</p>
      {w.times?.length > 0 && <details><summary>Timeline</summary><pre>{w.times.join('\n')}</pre></details>}
      {(ev.length > 0 || w.tail?.length > 0) && (
        <details><summary>Evidence</summary>
          {ev.length > 0 && <pre data-ev="errors">{ev.join('\n')}</pre>}
          {w.tail?.length > 0 && <><p>The launch log's last lines:</p><pre data-ev="tail">{w.tail.join('\n')}</pre></>}
        </details>
      )}
      <div className="acts">
        {l ? <button type="button" className="give" data-focus="d-relaunch" disabled={busy} aria-busy={busy} onClick={() => void go()}>{busy ? 'Relaunching…' : arm ? 'Click again to relaunch' : 'Relaunch the same round'}</button>
          : <p>No record of the last launch (it ran before relaunch existed): the pass relaunches it.</p>}
      </div>
      {said && <p role="status" className={cx('rsaid', !said[1] && 'bad')}>{said[0]}</p>}
    </Card>
  );
}
