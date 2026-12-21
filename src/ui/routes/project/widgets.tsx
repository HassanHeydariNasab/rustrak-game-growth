import { Button, Panel } from '@rustrak/ui';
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
    <Panel title="Analytics widgets" hint="Customize this project’s layout. Your widgets are saved in this browser." actions={<div className="gg-widget-toolbar">
        <Button type="button" onClick={refresh}>Refresh widgets</Button>
        <Button type="button" variant="primary" onClick={() => setEditing('add')} disabled={editing !== null}>Build widget</Button>
      </div>}>{null}</Panel>
    {saveError && <p role="alert" className="gg-empty">Browser storage is unavailable. Changes may be lost when you leave this tab.</p>}
    {editing === 'add' && <Panel title="Add a SQL widget">
      <SqlEditor initial={null} save={save} cancel={() => setEditing(null)} />
    </Panel>}
    {!widgets.length && <p className="gg-empty">Add a preset or build a custom widget.</p>}
    <div className="gg-widget-grid">
      {widgets.map(widget => {
        const { title, display } = widget;
        const currentEdit = editing !== 'add' && editing?.id === widget.id ? editing : null;
        return <div className={display === 'table' ? 'gg-widget-wide' : undefined} key={widget.id}>
          {currentEdit ? <Panel title="Edit SQL widget">
            <SqlEditor initial={currentEdit} save={save} cancel={() => setEditing(null)} />
          </Panel> : <Panel title={title} actions={<div className="gg-widget-toolbar">
            <Button size="xs" type="button" aria-label={'Edit ' + title} onClick={() => setEditing(widget)} disabled={editing !== null}>Edit</Button>
            <Button size="xs" type="button" aria-label={'Remove ' + title} onClick={() => persist(widgets.filter(item => item.id !== widget.id))}>Remove</Button>
          </div>}>
            <SqlResult widget={widget} />
          </Panel>}
        </div>;
      })}
    </div>
  </div>;
}
