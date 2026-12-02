import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { pluginKeys, usePlugin } from '@rustrak/plugin/ui';
import SqlEditor from './sql-editor';
import SqlResult from './sql-result';
import { displays, sqlStarterWidgets, type SqlDraft, type SqlWidget } from './sql-presets';

function readWidgets(key: string): SqlWidget[] {
  try {
    const saved = JSON.parse(localStorage.getItem(key) ?? 'null');
    if (Array.isArray(saved) && saved.every(widget => widget
      && typeof widget.id === 'string'
      && typeof widget.title === 'string'
      && typeof widget.sql === 'string'
      && Object.hasOwn(displays, widget.display))) return saved;
  } catch { /* Start with the presets when browser storage is unavailable. */ }
  return sqlStarterWidgets;
}

export default function Widgets({ projectId }: { projectId: number }) {
  const key = 'game-growth:sql-widgets:' + projectId;
  const [widgets, setWidgets] = useState(() => readWidgets(key));
  const [editing, setEditing] = useState<'add' | SqlWidget | null>(null);
  const [saveError, setSaveError] = useState(false);
  const ctx = usePlugin();
  const client = useQueryClient();

  function persist(layout: SqlWidget[]) {
    setWidgets(layout);
    try {
      localStorage.setItem(key, JSON.stringify(layout));
      setSaveError(false);
    } catch {
      setSaveError(true);
    }
  }

  function save(draft: SqlDraft) {
    const original = editing === 'add' ? null : editing;
    persist(original ? widgets.map(widget => widget.id === original.id ? { ...draft, id: widget.id } : widget)
      : [...widgets, { ...draft, id: crypto.randomUUID() }]);
    setEditing(null);
  }

  function refresh() {
    void client.invalidateQueries({ queryKey: pluginKeys.route(ctx, '/widgets/sql').slice(0, -1) });
  }

  return <div className="gg-stack">
    <section className="gg-panel gg-widget-board-heading">
      <header><h2>Analytics widgets</h2><p>Customize this project’s layout. Your widgets are saved in this browser.</p></header>
      <div className="gg-widget-toolbar">
        <button type="button" onClick={refresh}>Refresh widgets</button>
        <button type="button" className="gg-primary" onClick={() => setEditing('add')} disabled={editing !== null}>Build widget</button>
      </div>
    </section>
    {saveError && <p role="alert" className="gg-empty">Browser storage is unavailable. Changes may be lost when you leave this tab.</p>}
    {editing === 'add' && <section className="gg-panel">
      <SqlEditor initial={null} save={save} cancel={() => setEditing(null)} />
    </section>}
    {!widgets.length && <p className="gg-empty">Add a preset or build a custom widget.</p>}
    <div className="gg-widget-grid">
      {widgets.map(widget => {
        const { title, display } = widget;
        const currentEdit = editing !== 'add' && editing?.id === widget.id ? editing : null;
        return <section className={'gg-panel' + (display === 'table' ? ' gg-widget-wide' : '')} key={widget.id}>
          {currentEdit ? <SqlEditor initial={currentEdit} save={save} cancel={() => setEditing(null)} /> : <>
            <header className="gg-widget-card-header">
              <h2>{title}</h2>
              <div className="gg-widget-toolbar">
                <button type="button" aria-label={'Edit ' + title} onClick={() => setEditing(widget)} disabled={editing !== null}>Edit</button>
                <button type="button" aria-label={'Remove ' + title} onClick={() => persist(widgets.filter(item => item.id !== widget.id))}>Remove</button>
              </div>
            </header>
            <SqlResult widget={widget} />
          </>}
        </section>;
      })}
    </div>
  </div>;
}
