import { Button, Input, Panel } from '@rustrak/ui';
import { PlatformOptions, platformLabel } from './platforms';
import { useState, type FormEvent } from 'react';
import { usePluginApi, usePluginMutation, usePluginPermissions } from '@rustrak/plugin/ui';

type Scalar = boolean | number | string;
type Rollout = { key: string; value: Scalar; percent: number; platform?: string; build?: string };
type Document = { values: Record<string, Scalar>; rollouts: Rollout[] };
type ValueType = 'string' | 'number' | 'boolean';
type ConfigRow = { key: string; type: ValueType; value: string; rollout?: Omit<Rollout, 'value'> & { value: string } };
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
    {any && <option value="">All platforms</option>}<PlatformOptions />
  </select></label>;
}

function configRows(document: Document): ConfigRow[] {
  return Object.entries(document.values).map(([key, value]) => {
    const rollout = document.rollouts.find(rule => rule.key === key);
    return { key, type: typeof value as ValueType, value: String(value), rollout: rollout && { ...rollout, value: String(rollout.value) } };
  });
}

function scalar(type: ValueType, value: string): Scalar {
  if (type === 'boolean') return value === 'true';
  if (type === 'number') {
    if (value.trim() === '' || !Number.isFinite(Number(value))) throw new Error('Enter a valid number.');
    return Number(value);
  }
  return value;
}

function ScalarInput({ type, value, change, writable, label }: { type: ValueType; value: string; change: (value: string) => void; writable: boolean; label: string }) {
  return type === 'boolean'
    ? <select aria-label={label} disabled={!writable} value={value} onChange={event => change(event.target.value)}><option>true</option><option>false</option></select>
    : <Input aria-label={label} type={type === 'number' ? 'number' : 'text'} required={type === 'number'} step="any" value={value} readOnly={!writable} onChange={event => change(event.target.value)} />;
}

function ConfigEditor({ history, writable }: { history: Revision[]; writable: boolean }) {
  const current = history[0];
  const [rows, setRows] = useState(() => configRows(current ? JSON.parse(current.document) : empty));
  function edit(index: number, changes: Partial<ConfigRow>) {
    setRows(previous => previous.map((row, i) => i === index ? { ...row, ...changes } : row));
  }
  const [note, setNote] = useState('');
  const [status, setStatus] = useState('');
  const [revision, setRevision] = useState(current?.revision ?? 0);
  const publish = usePluginMutation<{ expected_revision: number; document: Document; note: string }, void>('/config/publish');
  const preview = usePluginMutation<Player, Evaluation>('/config/preview');

  function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setStatus('');
    let document: Document;
    try {
      document = {
        values: Object.fromEntries(rows.map(row => [row.key, scalar(row.type, row.value)])),
        rollouts: rows.flatMap(row => row.rollout ? [{ ...row.rollout, key: row.key, value: scalar(row.type, row.rollout.value) }] : []),
      };
    } catch (error) { setStatus(problem(error)); return; }
    if (Object.keys(document.values).length !== rows.length || rows.some(({ key }) => !/^[a-z][a-z0-9_]{0,63}$/.test(key))) {
      setStatus('Each parameter needs a unique lowercase key.'); return;
    }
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
    <Panel title="Remote config" hint="Published values apply on the next client fetch. Target a rollout by platform, exact build, and percentage.">
      <form onSubmit={save} className="gg-control-editor">
        <div className="gg-scroll"><table className="gg-table gg-config-table">
          <thead><tr><th>Parameter</th><th>Type</th><th>Value</th>{writable && <th>Actions</th>}</tr></thead>
          <tbody>{rows.map(({ key, type, value, rollout }, index) => <tr key={index}>
            <td><Input aria-label="Parameter" value={key} readOnly={!writable} required onChange={event => edit(index, { key: event.target.value })} /></td>
            <td><select aria-label="Value type" value={type} disabled={!writable} onChange={event => {
              const nextType = event.target.value as ValueType;
              const next = nextType === 'boolean' ? 'false' : nextType === 'number' ? '0' : value;
              edit(index, { type: nextType, value: next, rollout: rollout && { ...rollout, value: next } });
            }}>
              <option value="string">String</option><option value="number">Number</option><option value="boolean">Boolean</option>
            </select></td>
            <td><ScalarInput type={type} label="Value" value={value} change={value => edit(index, { value })} writable={writable} />
              {rollout ? <details className="gg-example">
                <summary>Rollout · {rollout.percent}%</summary>
                <div className="gg-form">
                  <label>Override <ScalarInput type={type} label="Rollout value" value={rollout.value} writable={writable} change={value => edit(index, { rollout: { ...rollout, value } })} /></label>
                  <label>Traffic (%) <Input type="number" min="0" max="100" required value={rollout.percent} readOnly={!writable} onChange={event => edit(index, { rollout: { ...rollout, percent: Number(event.target.value) } })} /></label>
                  <label>Platform <select disabled={!writable} value={rollout.platform ?? ''} onChange={event => edit(index, { rollout: { ...rollout, platform: event.target.value } })}><option value="">All platforms</option><PlatformOptions /></select></label>
                  <label>Exact build <Input readOnly={!writable} value={rollout.build ?? ''} onChange={event => edit(index, { rollout: { ...rollout, build: event.target.value } })} /></label>
                  {writable && <Button type="button" onClick={() => edit(index, { rollout: undefined })}>Remove rollout</Button>}
                </div>
              </details> : writable && <Button variant="ghost" size="xs" className="gg-add-rollout" type="button" onClick={() => edit(index, { rollout: { key, value, percent: 10 } })}>Add rollout</Button>}
            </td>
            {writable && <td><Button type="button" onClick={() => setRows(previous => previous.filter((_, i) => i !== index))}>Remove</Button></td>}
          </tr>)}</tbody>
        </table></div>
        {writable && <Button type="button" disabled={rows.length >= 32} onClick={() => setRows(previous => [...previous, { key: '', type: 'string', value: '' }])}>Add parameter</Button>}
        {writable && <><label>Change note <Input value={note} onChange={event => setNote(event.target.value)} maxLength={120} /></label>
          <div className="gg-actions gg-control-actions">
            <Button type="button" onClick={() => { setRows(configRows(current ? JSON.parse(current.document) : empty)); setRevision(current?.revision ?? 0); setStatus(''); publish.reset(); }}>Reload published revision</Button>
            <Button variant="primary" type="submit" disabled={publish.isPending}>Publish configuration</Button>
          </div></>}
      </form>
      {(status || publish.isError) && <p role="status">{status || problem(publish.error)}</p>}
    </Panel>
    <Panel title="Preview published configuration" hint="Check targeting and experiment assignment without recording an exposure.">
      <form className="gg-form" onSubmit={check}>
        <label>Player ID <Input name="player" defaultValue="preview-player" required maxLength={96} /></label><Target />
        <label>Build <Input name="build" maxLength={100} placeholder="0.2.4" /></label>
        <Button type="submit" disabled={preview.isPending}>Evaluate</Button>
      </form>
      {preview.isError && <p role="alert">{problem(preview.error)}</p>}
      {preview.data && <pre aria-label="Evaluated configuration">{json(preview.data)}</pre>}
    </Panel>
    <Panel title="Version history" hint="Load an older revision into the editor and publish it to roll back.">
      {history.length ? <div className="gg-scroll"><table className="gg-table">
        <thead><tr><th scope="col">Revision</th><th scope="col">Published</th><th scope="col">Change note</th>{writable && <th scope="col">Actions</th>}</tr></thead>
        <tbody>{history.map(item => <tr key={item.revision}>
          <td>{item.revision}</td><td>{formatTime(item.published_at)}</td><td>{item.note || '—'}</td>
          {writable && <td><Button type="button" onClick={() => {
            setRows(configRows(JSON.parse(item.document))); setRevision(current.revision); setNote('Restore revision ' + item.revision);
            setStatus('Revision ' + item.revision + ' loaded into the editor.'); publish.reset();
          }}>Load revision {item.revision}</Button></td>}
        </tr>)}</tbody>
      </table></div> : <p className="gg-empty">No configuration has been published.</p>}
    </Panel>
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
    {writable && <Panel title="Start an A/B test" hint="Eligible players split 50/50. Use a game parameter that already has a safe client default.">
      <form className="gg-form" onSubmit={launch}>
        <label>Experiment key <Input name="key" required pattern="[a-z][a-z0-9_]*" maxLength={64} placeholder="first_match_hints" /></label>
        <label>Game parameter <Input name="parameter" required pattern="[a-z][a-z0-9_]*" maxLength={64} placeholder="show_hints" /></label>
        <Target any />
        <label>Exact build <Input name="build" maxLength={100} placeholder="All builds" /></label>
        <label>Eligible traffic (%) <Input name="traffic" type="number" min="1" max="100" defaultValue="10" required /></label>
        <label>Control value <Input name="control" required placeholder="false" /></label>
        <label>Treatment value <Input name="treatment" required placeholder="true" /></label>
        <Button variant="primary" type="submit" disabled={create.isPending}>Start test</Button>
      </form>
      {(message || create.isError) && <p role="status">{message || problem(create.error)}</p>}
    </Panel>}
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
      return <Panel key={experiment.experiment_key} title={experiment.experiment_key}
        hint={<>{status} · {experiment.parameter} · {experiment.traffic}% of eligible traffic · {experiment.platform ? platformLabel(experiment.platform) : 'All platforms'}{experiment.build ? ' · ' + experiment.build : ''}</>}>
        {mismatch && <p className="gg-warning" role="status">The exposure split differs from 50/50. Check assignment and delivery before interpreting the results.</p>}
        {total < 50 && <p>Fewer than 50 exposures. Exposure balance is still being measured.</p>}
        <div className="gg-scroll" tabIndex={0} aria-label="Scrollable experiment results"><table className="gg-table">
          <thead><tr><th scope="col">Variant</th><th scope="col">Value</th><th scope="col">Exposed</th><th scope="col">Matches observed</th><th scope="col">24h first-match conversion</th><th scope="col">Day 1 return</th></tr></thead>
          <tbody>{arms.map((arm, index) => <tr key={index}>
            <td>{index ? 'Treatment' : 'Control'}</td><td><code className="gg-experiment-value">{index ? experiment.treatment : experiment.control}</code></td>
            <td>{arm?.exposed ?? 0}</td><td>{arm?.observed ?? 0}</td>
            <td>{rate(arm?.completed ?? 0, arm?.match_eligible ?? 0)} ({arm?.completed ?? 0}/{arm?.match_eligible ?? 0})</td>
            <td>{rate(arm?.returned ?? 0, arm?.d1_eligible ?? 0)} ({arm?.returned ?? 0}/{arm?.d1_eligible ?? 0})</td>
          </tr>)}</tbody>
        </table></div>
        <p>Rates use players whose full observation window has elapsed.</p>
        {writable && experiment.state !== 'ended' && <div className="gg-actions gg-control-actions">
          <Button type="button" disabled={state.isPending} onClick={() => state.mutate({
            experiment_key: experiment.experiment_key, state: experiment.state === 'paused' ? 'running' : 'paused',
          })}>{experiment.state === 'paused' ? 'Resume test' : 'Pause test'}</Button>
          {ending === experiment.experiment_key
            ? <><Button type="button" onClick={() => setEnding(null)}>Cancel</Button>
              <Button type="button" disabled={state.isPending} onClick={() => state.mutate({
                experiment_key: experiment.experiment_key, state: 'ended',
              }, { onSuccess: () => setEnding(null) })}>Confirm end</Button></>
            : <Button type="button" onClick={() => setEnding(experiment.experiment_key)}>End test</Button>}
        </div>}
      </Panel>;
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
