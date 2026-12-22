import { PluginApiError, usePlugin } from '@rustrak/plugin/ui';

export async function pollAnalyticsJob<T>(ctx: ReturnType<typeof usePlugin>, path: string, input: object, signal: AbortSignal): Promise<T> {
  const url = `/api/projects/${ctx.projectId}/plugins/${ctx.pluginId}${path}`;
  const body = JSON.stringify({ id: crypto.randomUUID(), ...input });
  while (!signal.aborted) {
    const response = await fetch(url, {
      method: 'POST', credentials: 'same-origin', headers: { 'Content-Type': 'application/json' },
      body, signal,
    });
    if (!response.ok) {
      const detail = await response.json().catch(() => null);
      throw new PluginApiError(response.status, detail?.detail ?? 'Could not run the analytics query.');
    }
    const reply: T | { pending: true } = await response.json();
    if (!(typeof reply === 'object' && reply !== null && 'pending' in reply)) return reply as T;
    await new Promise(resolve => setTimeout(resolve, 750));
  }
  signal.throwIfAborted();
  throw new Error('Query cancelled.');
}
