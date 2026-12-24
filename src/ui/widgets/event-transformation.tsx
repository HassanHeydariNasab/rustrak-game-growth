import { useState } from 'react';
import { useQueryClient } from '@tanstack/react-query';
import { defineWidget, pluginKeys, usePlugin, usePluginSettings, type WidgetProps } from '@rustrak/plugin/ui';
import { Button } from '@rustrak/ui';

export const config = defineWidget({ zone: 'plugin.setup' });

export default function EventTransformation({ projectId }: WidgetProps<'plugin.setup'>) {
  const { pluginId } = usePlugin();
  const settings = usePluginSettings();
  const cache = useQueryClient();
  const [draft, setDraft] = useState<string>();
  const [saving, setSaving] = useState(false);
  const [message, setMessage] = useState('');
  const saved = settings.data?.eventTransformationSql ?? '';

  async function save() {
    if (draft === undefined) return;
    setSaving(true);
    setMessage('');
    try {
      const response = await fetch(`/api/projects/${projectId}/plugin-settings/${encodeURIComponent(pluginId)}`, {
        method: 'PUT',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ eventTransformationSql: draft.trim() || null }),
      });
      if (!response.ok) throw new Error('Could not save the event transformation.');
      await cache.invalidateQueries({ queryKey: pluginKeys.settings(pluginId, projectId) });
      setDraft(undefined);
      setMessage('Saved');
    } catch (error) {
      setMessage(error instanceof Error ? error.message : 'Could not save the event transformation.');
    } finally {
      setSaving(false);
    }
  }

  return <form onSubmit={event => { event.preventDefault(); void save(); }}>
    <label htmlFor="game-growth-event-sql">Event transformation SQL</label>
    <textarea id="game-growth-event-sql" rows={10} maxLength={4096} spellCheck={false}
      style={{ display: 'block', width: '100%', fontFamily: 'monospace' }}
      value={draft ?? saved} disabled={saving || !settings.isSuccess}
      onChange={event => { setDraft(event.target.value); setMessage(''); }} />
    <Button type="submit" disabled={saving || !settings.isSuccess || draft === undefined || draft === saved}>
      Save transformation
    </Button>
    <span role="status">{message}</span>
  </form>;
}
