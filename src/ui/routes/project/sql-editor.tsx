import { useEffect, useRef, useState, type FormEvent } from 'react';
import { usePluginApi } from '@rustrak/plugin/ui';
import SqlResult from './sql-result';
import { displays, sqlPresets, type SqlDraft } from './sql-presets';

type Attribute = { name: string; type: 'boolean' | 'number' | 'string' | 'json' };

function Attributes() {
  const fields = usePluginApi<Attribute[]>('/widgets/fields');
  if (fields.isError) return <p role="alert">Could not load log attributes.</p>;
  if (!fields.data) return <p role="status">Loading log attributes…</p>;
  if (!fields.data.length) return <p>No attributes found in this period.</p>;
  return <ul className="gg-sql-fields">{fields.data.map(field =>
    <li key={field.name}><code>{field.name}</code> <small>{field.type}</small></li>,
  )}</ul>;
}

export default function SqlEditor({ initial, save, cancel }: {
  initial: SqlDraft | null; save: (draft: SqlDraft) => void; cancel: () => void;
}) {
  const [draft, setDraft] = useState<SqlDraft>(initial ?? sqlPresets.custom);
  const [preset, setPreset] = useState<keyof typeof sqlPresets>('custom');
  const [preview, setPreview] = useState<{ widget: SqlDraft; attempt: number } | null>(null);
  const [showFields, setShowFields] = useState(false);
  const editor = useRef<HTMLTextAreaElement>(null);
  useEffect(() => { editor.current?.focus({ preventScroll: true }); }, []);
  const change = (changes: Partial<SqlDraft>) => setDraft(current => ({ ...current, ...changes }));

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (draft.title.trim() && draft.sql.trim()) save({ ...draft, title: draft.title.trim() });
  }

  return <>
    <header><h2>{initial ? 'Edit SQL widget' : 'Add a SQL widget'}</h2></header>
    <form className="gg-widget-form" onSubmit={submit}>
      {!initial && <label>Preset <select aria-label="Preset" value={preset} onChange={event => {
        const selected = event.target.value as keyof typeof sqlPresets;
        setPreset(selected);
        setDraft(sqlPresets[selected]);
        setPreview(null);
      }}>
        {Object.entries(sqlPresets).map(([id, item]) => <option key={id} value={id}>{item.title}</option>)}
      </select></label>}
      <label>Title <input required maxLength={80} value={draft.title} onChange={event => change({ title: event.target.value })} /></label>
      <label>Display <select aria-label="Display" value={draft.display} onChange={event => change({ display: event.target.value as SqlDraft['display'] })}>
        {Object.entries(displays).map(([id, label]) => <option key={id} value={id}>{label}</option>)}
      </select></label>
      <label className="gg-sql-editor">SQL <textarea aria-label="SQL" ref={editor} required rows={8} maxLength={12000} spellCheck={false}
        value={draft.sql} onChange={event => change({ sql: event.target.value })} />
      </label>
      <div className="gg-sql-editor">
        <p>Query <code>events</code> for deduplicated landing and game events. Filter by <code>event_source</code> to select either type. Change <code>'UTC'</code> in a preset to use a different time zone for its day or hour groups.</p>
        <details onToggle={event => setShowFields(event.currentTarget.open)}>
          <summary>Log attributes</summary>
          <p>Read an attribute with <code>attributes -&gt; 'utm_source' -&gt;&gt; 'value'</code>.</p>
          {showFields && <Attributes />}
        </details>
      </div>
      <div className="gg-widget-toolbar">
        <button type="button" disabled={!draft.sql.trim()}
          onClick={() => setPreview(previous => ({ widget: draft, attempt: (previous?.attempt ?? 0) + 1 }))}>Run query</button>
        <button className="gg-primary" type="submit">{initial ? 'Save changes' : 'Add widget'}</button>
        <button type="button" onClick={cancel}>Cancel</button>
      </div>
    </form>
    {preview && <SqlResult widget={preview.widget} attempt={preview.attempt} />}
  </>;
}
