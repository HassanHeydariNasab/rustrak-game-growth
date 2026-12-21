import { useEffect, useState, type ComponentType } from 'react';
import { useQuery } from '@tanstack/react-query';
import { PluginApiError, pluginKeys, publicUrl, usePlugin } from '@rustrak/plugin/ui';
import type { SqlDraft } from './sql-presets';
import Table from './report-table';
import { formatColumnLabel, formatSqlValue } from './sql-result-format';

export type Cell = string | number | boolean | null | Cell[] | { [name: string]: Cell };
export type ResultRow = Record<string, Cell>;
export type Column = { name: string; type: 'number' | 'boolean' | 'datetime' | 'string' | 'json' };
export type Result = { columns: Column[]; rows: ResultRow[]; truncated: boolean };

type Renderers = {
  Table: ComponentType<{ result: Result }>;
  Chart: ComponentType<{ result: Result; display: 'line' | 'bar' }>;
};
let rendererModule: Promise<Renderers> | undefined;

function loadRenderers(url: string): Promise<Renderers> {
  rendererModule ??= new Promise<Renderers>((resolve, reject) => {
    const script = document.createElement('script');
    script.src = url;
    script.onload = () => {
      const module = (globalThis as typeof globalThis & { __gameGrowthSqlRenderers?: Renderers }).__gameGrowthSqlRenderers;
      if (module?.Table && module?.Chart) resolve(module);
      else reject(new Error('Widget renderers could not register.'));
    };
    script.onerror = () => reject(new Error('Widget renderers could not load.'));
    document.head.append(script);
  }).catch(error => {
    rendererModule = undefined;
    throw error;
  });
  return rendererModule;
}

function RenderResult({ result, display }: { result: Result; display: Exclude<SqlDraft['display'], 'metric'> }) {
  const ctx = usePlugin();
  const url = publicUrl(ctx, 'sql-renderers.js');
  const [renderers, setRenderers] = useState<Renderers>();
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    let active = true;
    void loadRenderers(url).then(module => {
      if (active) setRenderers(module);
    }, () => {
      if (active) setFailed(true);
    });
    return () => { active = false; };
  }, [url]);
  if (renderers) return display === 'table' ? <renderers.Table result={result} />
    : <renderers.Chart result={result} display={display} />;
  if (failed) return <>
    <p role="alert">Could not load the interactive view.</p>
    <Table columns={result.columns.map(column => formatColumnLabel(column.name))}
      rows={result.rows.map(row => result.columns.map(column => formatSqlValue(row[column.name], column.type)))}
      empty="No rows returned." />
  </>;
  return <p role="status">Loading widget…</p>;
}

export default function SqlResult({ widget, attempt }: { widget: SqlDraft; attempt?: number }) {
  const ctx = usePlugin();
  const query = useQuery({
    queryKey: pluginKeys.route(ctx, '/widgets/sql', { sql: widget.sql, attempt }),
    queryFn: async ({ signal }): Promise<Result> => {
      const id = crypto.randomUUID();
      const url = '/api/projects/' + ctx.projectId + '/plugins/' + ctx.pluginId + '/widgets/sql/job';
      const body = JSON.stringify({ id, sql: widget.sql });
      while (!signal.aborted) {
        const response = await fetch(url, {
          method: 'POST', credentials: 'same-origin', headers: { 'Content-Type': 'application/json' },
          body, signal,
        });
        if (!response.ok) {
          const detail = await response.json().catch(() => null);
          throw new PluginApiError(response.status, detail?.detail ?? 'Could not run this query.');
        }
        const reply: Result | { pending: true } = await response.json();
        if (!('pending' in reply)) return reply;
        await new Promise(resolve => setTimeout(resolve, 750));
      }
      signal.throwIfAborted();
      throw new Error('Query cancelled.');
    },
    retry: false,
  });
  if (query.isError) return <p className="gg-empty" role="alert">{query.error.message}</p>;
  if (!query.data) return <p className="gg-empty" role="status">Running query…</p>;
  const result = query.data;
  if (!result.rows.length) return <p className="gg-empty">No rows returned.</p>;
  return <>
    {result.truncated && <p className="gg-note">Showing the first {result.rows.length} rows. Add a filter or aggregate the results in SQL.</p>}
    {widget.display !== 'metric' && <RenderResult result={result} display={widget.display} />}
    {widget.display === 'metric' && (result.rows.length === 1 && result.columns.length === 1 &&
      result.columns[0].type === 'number' && !result.truncated
      ? <div className="gg-widget-totals"><div><strong>{formatSqlValue(result.rows[0][result.columns[0].name])}</strong></div></div>
      : <p className="gg-empty">Return one row with one numeric column for a single number.</p>)}
  </>;
}
