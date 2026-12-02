import { useState, type FormEvent } from 'react';
import { usePluginApi, usePluginMutation, usePluginPermissions } from '@rustrak/plugin/ui';

type Scalar = boolean | number | string;
type Document = {
  values: Record<string, Scalar>;
  rollouts: { key: string; value: Scalar; percent: number; platform?: string; build?: string }[];
};
type Revision = { revision: number; document: string; note: string; published_at: number };
type Player = { player_id: string; platform: string; build: string };
type Evaluation = { revision: number; values: Record<string, Scalar>; assignments: Record<string, { experiment_key: string; variant: string }> };
type NewExperiment = {
  experiment_key: string; parameter: string; platform: string; build: string; traffic: number; control: Scalar; treatment: Scalar;
};
type Experiment = Omit<NewExperiment, 'control' | 'treatment'> & { control: string; treatment: string; state: 'running' | 'paused' | 'ended'; started_at: number; ended_at: number | null };
type Arm = { experiment_key: string; variant: string; exposed: number; observed: number; match_eligible: number; completed: number; d1_eligible: number; returned: number };
type ControlData = { history: Revision[]; experiments: Experiment[]; outcomes: Arm[] };

const json = (value: unknown) => JSON.stringify(value, null, 2);
const empty: Document = { values: {}, rollouts: [] };
const formatTime = (unix: number) => new Date(unix * 1000).toLocaleString();
const rate = (successes: number, population: number) => population ? (successes * 100 / population).toFixed(1) + '%' : '—';
const problem = (error: unknown) => error instanceof Error && error.message ? error.message : 'The request failed.';
const field = (form: FormData, name: string) => String(form.get(name) ?? '').trim();

function Target({ any = false }: { any?: boolean }) {
  return <label>Platform <select aria-label="Target platform" name="platform" defaultValue={any ? '' : 'web'}>
    {any && <option value="">All platforms</option>}<option value="web">Web</option><option value="android">Android</option>
  </select></label>;
}

function ConfigEditor({ history, writable }: { history: Revision[]; writable: boolean }) {
  const current = history[0];
  const [draft, setDraft] = useState(() => json(current ? JSON.parse(current.document) : empty));
  const [note, setNote] = useState('');
  const [status, setStatus] = useState('');
  const [revision, setRevision] = useState(current?.revision ?? 0);
  const publish = usePluginMutation<{ expected_revision: number; document: Document; note: string }, void>('/config/publish');
  const preview = usePluginMutation<Player, Evaluation>('/config/preview');

  function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setStatus('');
    let document: Document;
    try { document = JSON.parse(draft); }
    catch { setStatus('Enter a valid JSON document.'); return; }
    publish.mutate({ expected_revision: revision, document, note }, {
      onSuccess: () => { setStatus('Published revision ' + (revision + 1) + '.'); setRevision(revision + 1); setNote(''); },
    });
  }

  function check(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    preview.mutate({ player_id: field(form, 'player'), platform: field(form, 'platform'), build: field(form, 'build') });
  }
  return <div className="gg-stack">
    <section className="gg-panel">
      <header><h2>Remote config</h2><p>Published values apply on the next client fetch. Target a rollout by platform, exact build, and percentage.</p></header>
      <form onSubmit={save} className="gg-control-editor">
        <label>Configuration JSON
          <textarea value={draft} readOnly={!writable} onChange={event => setDraft(event.target.value)} rows={10} spellCheck={false} />
        </label>
        {writable && <><label>Change note <input value={note} onChange={event => setNote(event.target.value)} maxLength={120} /></label>
          <div className="gg-actions gg-control-actions">
            <button type="button" onClick={() => { setDraft(json(current ? JSON.parse(current.document) : empty)); setRevision(current?.revision ?? 0); setStatus(''); publish.reset(); }}>Reload published revision</button>
            <button className="gg-primary" type="submit" disabled={publish.isPending}>Publish configuration</button>
          </div></>}
      </form>
      {(status || publish.isError) && <p role="status">{status || problem(publish.error)}</p>}
      <details className="gg-example"><summary>Configuration example</summary>
        <pre>{json({ values: { default_turn_based: false }, rollouts: [{ key: 'default_turn_based', value: true, percent: 10, platform: 'web', build: '0.2.4' }] })}</pre>
      </details>
    </section>
    <section className="gg-panel">
      <header><h2>Preview player configuration</h2><p>Check targeting and experiment assignment without recording an exposure.</p></header>
      <form className="gg-form" onSubmit={check}>
        <label>Player ID <input name="player" defaultValue="preview-player" required maxLength={96} /></label><Target />
        <label>Build <input name="build" maxLength={100} placeholder="0.2.4" /></label>
        <button type="submit" disabled={preview.isPending}>Evaluate</button>
      </form>
      {preview.isError && <p role="alert">{problem(preview.error)}</p>}
      {preview.data && <pre aria-label="Evaluated configuration">{json(preview.data)}</pre>}
    </section>
    <section className="gg-panel">
      <header><h2>Version history</h2><p>Load an older revision into the editor and publish it to roll back.</p></header>
      {history.length ? <div className="gg-scroll"><table className="gg-table">
        <thead><tr><th scope="col">Revision</th><th scope="col">Published</th><th scope="col">Change note</th>{writable && <th scope="col">Actions</th>}</tr></thead>
        <tbody>{history.map(item => <tr key={item.revision}>
          <td>{item.revision}</td><td>{formatTime(item.published_at)}</td><td>{item.note || '—'}</td>
          {writable && <td><button type="button" onClick={() => {
            setDraft(json(JSON.parse(item.document))); setRevision(current.revision); setNote('Restore revision ' + item.revision);
            setStatus('Revision ' + item.revision + ' loaded into the editor.'); publish.reset();
          }}>Load revision {item.revision}</button></td>}
        </tr>)}</tbody>
      </table></div> : <p className="gg-empty">No configuration has been published.</p>}
    </section>
  </div>;
}

function Experiments({ experiments, outcomes, writable }: { experiments: Experiment[]; outcomes: Arm[]; writable: boolean }) {
  const create = usePluginMutation<NewExperiment, void>('/experiments/create');
  const state = usePluginMutation<{ experiment_key: string; state: Experiment['state'] }, void>('/experiments/state');
  const [message, setMessage] = useState('');
  const [ending, setEnding] = useState<string | null>(null);

  function launch(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const form = new FormData(event.currentTarget);
    setMessage('');
    try {
      create.mutate({
        experiment_key: field(form, 'key'), parameter: field(form, 'parameter'),
        platform: field(form, 'platform'), build: field(form, 'build'), traffic: Number(field(form, 'traffic')),
        control: JSON.parse(field(form, 'control')), treatment: JSON.parse(field(form, 'treatment')),
      }, { onSuccess: () => setMessage('Experiment started.') });
    } catch { setMessage('Use JSON booleans, numbers, or quoted strings for variant values.'); }
  }

  return <div className="gg-stack">
    {writable && <section className="gg-panel">
      <header><h2>Start an A/B test</h2><p>Eligible players split 50/50. Use a game parameter that already has a safe client default.</p></header>
      <form className="gg-form" onSubmit={launch}>
        <label>Experiment key <input name="key" required pattern="[a-z][a-z0-9_]*" maxLength={64} placeholder="first_match_pace" /></label>
        <label>Game parameter <input name="parameter" required pattern="[a-z][a-z0-9_]*" maxLength={64} placeholder="default_turn_based" /></label>
        <Target any />
        <label>Exact build <input name="build" maxLength={100} placeholder="All builds" /></label>
        <label>Eligible traffic (%) <input name="traffic" type="number" min="1" max="100" defaultValue="10" required /></label>
        <label>Control value <input name="control" required placeholder="false" /></label>
        <label>Treatment value <input name="treatment" required placeholder="true" /></label>
        <button className="gg-primary" type="submit" disabled={create.isPending}>Start test</button>
      </form>
      {(message || create.isError) && <p role="status">{message || problem(create.error)}</p>}
    </section>}
    {state.isError && <p role="alert">{problem(state.error)}</p>}
    {!experiments.length && <p className="gg-empty">No experiments yet.</p>}
    {experiments.map(experiment => {
      const byVariant = (name: string) => outcomes.find(row => row.experiment_key === experiment.experiment_key && row.variant === name);
      const arms = [byVariant('control'), byVariant('treatment')];
      const control = arms[0]?.exposed ?? 0;
      const treatment = arms[1]?.exposed ?? 0;
      const total = control + treatment;
      const mismatch = total >= 50 && (control - treatment) ** 2 / total >= 6.635;
      const status = experiment.state[0].toUpperCase() + experiment.state.slice(1);
      return <section className="gg-panel" key={experiment.experiment_key}>
        <header><h2>{experiment.experiment_key}</h2>
          <p>{status} · {experiment.parameter} · {experiment.traffic}% of eligible traffic · {experiment.platform || 'All platforms'}{experiment.build ? ' · ' + experiment.build : ''}</p>
        </header>
        {mismatch && <p className="gg-warning" role="status">The exposure split differs from 50/50. Check assignment and delivery before interpreting the results.</p>}
        {total < 50 && <p>Fewer than 50 exposures. Exposure balance is still being measured.</p>}
        <div className="gg-scroll"><table className="gg-table">
          <thead><tr><th scope="col">Variant</th><th scope="col">Value</th><th scope="col">Exposed</th><th scope="col">Matches observed</th><th scope="col">24h first-match conversion</th><th scope="col">Day 1 return</th></tr></thead>
          <tbody>{arms.map((arm, index) => <tr key={index}>
            <td>{index ? 'Treatment' : 'Control'}</td><td><code>{index ? experiment.treatment : experiment.control}</code></td>
            <td>{arm?.exposed ?? 0}</td><td>{arm?.observed ?? 0}</td>
            <td>{rate(arm?.completed ?? 0, arm?.match_eligible ?? 0)} ({arm?.completed ?? 0}/{arm?.match_eligible ?? 0})</td>
            <td>{rate(arm?.returned ?? 0, arm?.d1_eligible ?? 0)} ({arm?.returned ?? 0}/{arm?.d1_eligible ?? 0})</td>
          </tr>)}</tbody>
        </table></div>
        <p>Rates use players whose full observation window has elapsed.</p>
        {writable && experiment.state !== 'ended' && <div className="gg-actions gg-control-actions">
          <button type="button" disabled={state.isPending} onClick={() => state.mutate({
            experiment_key: experiment.experiment_key, state: experiment.state === 'paused' ? 'running' : 'paused',
          })}>{experiment.state === 'paused' ? 'Resume test' : 'Pause test'}</button>
          {ending === experiment.experiment_key
            ? <><button type="button" onClick={() => setEnding(null)}>Cancel</button>
              <button type="button" disabled={state.isPending} onClick={() => state.mutate({
                experiment_key: experiment.experiment_key, state: 'ended',
              }, { onSuccess: () => setEnding(null) })}>Confirm end</button></>
            : <button type="button" onClick={() => setEnding(experiment.experiment_key)}>End test</button>}
        </div>}
      </section>;
    })}
  </div>;
}

export default function LiveControls({ section }: { section: 'Remote config' | 'Experiments' }) {
  const controls = usePluginApi<ControlData>('/controls');
  const { can } = usePluginPermissions();
  if (controls.isError) return <p className="gg-empty" role="alert">Live controls could not load. Check your permissions and try again.</p>;
  if (!controls.data) return <p className="gg-empty" role="status">Loading live controls…</p>;
  const writable = can('controls', 'update');
  return section === 'Remote config'
    ? <ConfigEditor history={controls.data.history} writable={writable} />
    : <Experiments experiments={controls.data.experiments} outcomes={controls.data.outcomes} writable={writable} />;
}
