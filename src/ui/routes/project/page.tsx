import { useState, type FormEvent, type ReactNode } from 'react';
import { useQuery } from '@tanstack/react-query';
import { pollAnalyticsJob } from './analytics-job';
import { definePage, type PageProps, pluginKeys, usePluginMutation, usePluginPermissions, usePlugin } from '@rustrak/plugin/ui';
import { Button, Input, Panel, Figure, FigureStrip, SettingsHeader, Tabs, Tab as RustrakTab, TabList, TabPanel } from '@rustrak/ui';
import './growth.css';
import LiveControls from './live-controls';
import Table from './report-table';
import Widgets from './widgets';
import { PlatformOptions, platformLabel } from './platforms';

export const config = definePage({
  sidebar: { label: 'nav.growth', icon: 'performance', rank: 1 },
  requires: 'analytics:read',
});

type Retention = number | null;
type Campaign = { source: string; campaign: string; players: number; d1: Retention; d7: Retention; net: number; spend: number | null };
type Report = {
  today: number; active: number; new_players: number; sessions: number; ended_sessions: number;
  play_seconds: number; match_players: number; matches: number; d1: Retention; d7: Retention; d30: Retention;
  first_match_players: number;
  trend: { day: string; active: number; sessions: number; new_players: number }[];
  cohorts: { day: string; players: number; d1: Retention; d7: Retention; d30: Retention }[];
  campaigns: Campaign[];
  devices: { platform: string; device: string; os: string; browser: string; build: string; players: number; sessions: number }[];
  levels: { level: string; started: number; completed: number; failed: number }[];
  finance: { purchases: number; ads: number; refunds: number; spend: number | null; paying_players: number; purchase_records: number; records: number };
};

const tabs = ['Overview', 'Widgets', 'Campaigns', 'Retention', 'Progression', 'Devices', 'Revenue', 'Remote config', 'Experiments', 'Setup'] as const;
type Tab = typeof tabs[number];
const integer = new Intl.NumberFormat(undefined, { maximumFractionDigits: 0 });
const decimal = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 });
const percent = new Intl.NumberFormat(undefined, { style: 'percent', maximumFractionDigits: 1 });
const count = (value: number) => integer.format(value);
const units = (value: number, singular: string) => count(value) + ' ' + singular + (value === 1 ? '' : 's');
const pct = (value: Retention) => value === null ? '—' : percent.format(value);
const money = (micros: number | null, currency: string) =>
  micros === null ? '—' : new Intl.NumberFormat(undefined, { style: 'currency', currency }).format(micros / 1_000_000);
const ratio = (a: number, b: number) => b > 0 ? a / b : null;
const dateLabel = (value: string) =>
  new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', timeZone: 'UTC' }).format(new Date(value));
const campaignLabel = (campaign: Campaign) =>
  [campaign.source, campaign.campaign].filter(Boolean).join(' / ') || 'Unattributed';
const today = () => new Date().toISOString().slice(0, 10);

function Metric({ label, value, detail }: { label: string; value: ReactNode; detail: string }) {
  return <Figure label={label} value={value} footnote={detail} />;
}

function Activity({ trend }: { trend: Report['trend'] }) {
  const max = Math.max(1, ...trend.map(point => point.active));
  const [selected, select] = useState<string | null>(null);
  const point = trend.find(entry => entry.day === selected) ?? trend.at(-1);
  return <Panel title="Daily active players" hint="Unique players with a session start, grouped by UTC day.">
    {point && <div className="gg-chart-summary" aria-live="polite">
      <strong>{count(point.active)}</strong><span>{dateLabel(point.day)} · {count(point.new_players)} new · {units(point.sessions, 'session')}</span>
    </div>}
    <div className="gg-chart" role="group" aria-label="Daily activity chart">
      {trend.map(entry => <button type="button" key={entry.day}
        className={entry.day === point?.day ? 'gg-selected-bar' : ''} onFocus={() => select(entry.day)}
        onPointerEnter={() => select(entry.day)} onClick={() => select(entry.day)}
        aria-label={dateLabel(entry.day) + ': ' + units(entry.active, 'active player')}>
        <span style={{ height: Math.max(2, 100 * entry.active / max) + '%' }} />
      </button>)}
    </div>
    {trend.length > 1 && <div className="gg-chart-axis"><span>{dateLabel(trend[0].day)}</span><span>{dateLabel(trend[trend.length - 1].day)}</span></div>}
  </Panel>;
}

function Funnel({ newPlayers, firstMatchPlayers }: { newPlayers: number; firstMatchPlayers: number }) {
  const steps = [
    { label: 'First session', players: newPlayers },
    { label: 'First match completed', players: firstMatchPlayers },
  ];
  return <Panel title="First-match funnel" hint="New players who reached each step in order during the selected period.">
    <ol className="gg-funnel">{steps.map(({ label, players }, index) => {
      const share = ratio(players, newPlayers);
      return <li key={label}>
        <div><span>{label}</span><strong>{count(players)} · {pct(share)}</strong></div>
        <div className="gg-meter"><span style={{ width: (100 * (share ?? 0)) + '%' }} /></div>
        {index > 0 && <small>{share === null ? '—' : pct(1 - share) + ' drop-off from the previous step'}</small>}
      </li>;
    })}</ol>
  </Panel>;
}

function downloadCampaigns(rows: Campaign[], currency: string) {
  const quote = (value: string | number | null) => {
    let field = String(value ?? '');
    if (typeof value === 'string' && /^[\s=+\-@]/.test(field)) field = "'" + field;
    return '"' + field.replaceAll('"', '""') + '"';
  };
  const contents = [
    ['Source', 'Campaign', 'New players', 'D1', 'D7', 'Currency', 'Net revenue', 'Spend', 'Period ROAS'],
    ...rows.map(row => [row.source, row.campaign, row.players, row.d1, row.d7, currency, row.net / 1e6,
      row.spend === null ? null : row.spend / 1e6, ratio(row.net, row.spend ?? 0)]),
  ].map(row => row.map(quote).join(',')).join('\r\n');
  const url = URL.createObjectURL(new Blob([contents], { type: 'text/csv;charset=utf-8' }));
  const link = document.createElement('a');
  link.href = url;
  link.download = 'game-growth-campaigns.csv';
  link.click();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

function Campaigns({ rows, currency, drill }: { rows: Campaign[]; currency: string; drill: (campaign: Campaign) => void }) {
  return <Panel title="Campaign scorecard" hint="Click a campaign to filter every report. ROAS compares revenue with spend in the selected period.">
    {!!rows.length && <div className="gg-actions"><Button type="button" onClick={() => downloadCampaigns(rows, currency)}>Download CSV</Button></div>}
    <Table columns={['Campaign', 'New players', 'D1', 'D7', 'Net revenue', 'Spend', 'Cost / new player', 'Period ROAS']}
      rows={rows.map(row => [
        <Button className="gg-campaign-label" variant="ghost" type="button" onClick={() => drill(row)}>{campaignLabel(row)}</Button>,
        count(row.players), pct(row.d1), pct(row.d7), money(row.net, currency), money(row.spend, currency),
        money(row.spend === null ? null : ratio(row.spend, row.players), currency),
        pct(ratio(row.net, row.spend ?? 0)),
      ])} empty="Campaigns appear after a first session or finance record arrives." />
  </Panel>;
}

type FinanceInput = { record_id: string; platform: string; kind: 'spend'; occurred_at: number; currency: string; micros: number; source: string; campaign: string };
function SpendForm({ currency }: { currency: string }) {
  const submit = usePluginMutation<FinanceInput, void>('/finance');
  const [message, setMessage] = useState('');
  const [recordId, setRecordId] = useState(() => crypto.randomUUID());
  function save(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setMessage('');
    const fields = new FormData(event.currentTarget);
    const value = (key: string) => String(fields.get(key) ?? '').trim();
    const micros = Math.round(Number(value('amount')) * 1e6);
    const occurred = Date.parse(value('day') + 'T00:00:00Z') / 1000;
    if (!Number.isSafeInteger(micros) || micros <= 0 || !Number.isFinite(occurred)) {
      setMessage('Enter a valid date and positive amount.');
      return;
    }
    submit.mutate({
      platform: value('platform'), kind: 'spend', source: value('source'), campaign: value('campaign'),
      record_id: recordId, currency, occurred_at: occurred, micros,
    }, { onSuccess: () => {
      setRecordId(crypto.randomUUID());
      setMessage('Spend recorded.');
    } });
  }
  return <Panel title="Record campaign spend" hint="Enter spend for one campaign, platform, and UTC date. Use the same source and campaign values as the tagged links.">
    <form className="gg-form" onSubmit={save}>
      <label>Date <Input name="day" type="date" required defaultValue={today()} max={today()} /></label>
      <label>Platform <select name="platform" aria-label="Platform" defaultValue="android"><PlatformOptions /></select></label>
      <label>Source <Input name="source" required maxLength={100} placeholder="newsletter" /></label>
      <label>Campaign <Input name="campaign" required maxLength={100} placeholder="launch" /></label>
      <label>Amount ({currency}) <Input name="amount" type="number" min="0.000001" step="0.000001" required /></label>
      <Button variant="primary" disabled={submit.isPending} type="submit">{submit.isPending ? 'Saving…' : 'Record spend'}</Button>
    </form>
    <p role="status">{message || (submit.isError ? 'Could not record spend. Check the fields and your project permissions.' : '')}</p>
  </Panel>;
}

function Copy({ text }: { text: string }) {
  const [message, setMessage] = useState('');
  return <div className="gg-copy"><Input boxClassName="gg-copy-field" className="font-mono" aria-label="Copyable value" readOnly value={text} onFocus={event => event.target.select()} />
    <Button type="button" onClick={async () => {
      try { await navigator.clipboard.writeText(text); setMessage('Copied'); }
      catch { setMessage('Select and copy the field'); }
    }}>Copy</Button><span role="status">{message}</span></div>;
}

function CampaignLinkBuilder() {
  const [link, setLink] = useState('');
  const [error, setError] = useState('');
  const [platform, setPlatform] = useState('web');
  function build(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    setLink('');
    setError('');
    const data = new FormData(event.currentTarget);
    try {
      const url = new URL(String(data.get('url')));
      if (!['https:', 'http:'].includes(url.protocol) || url.username || url.password) throw new Error();
      if (platform === 'android' && (url.hostname !== 'play.google.com' || url.pathname !== '/store/apps/details' || !url.searchParams.get('id'))) {
        setError('Enter a Google Play app details URL with a package id.');
        return;
      }
      const target = platform === 'android' ? new URLSearchParams(url.searchParams.get('referrer') ?? '') : url.searchParams;
      for (const field of ['utm_source', 'utm_medium', 'utm_campaign']) {
        const value = String(data.get(field)).trim();
        if (value) target.set(field, value);
      }
      if (platform === 'android') url.searchParams.set('referrer', target.toString());
      setLink(url.toString());
    } catch { setError('Enter a valid HTTPS or HTTP destination URL.'); }
  }
  return <Panel title="Campaign link builder" hint="Use a tagged URL for web or attach the same tags to the Google Play install referrer.">
    <form className="gg-form" onSubmit={build}>
      <label>Destination <select aria-label="Destination" value={platform} onChange={event => { setPlatform(event.target.value); setLink(''); setError(''); }}>
        <option value="web">Web game</option><option value="android">Google Play</option>
      </select></label>
      <label>Destination URL <Input name="url" type="url" required placeholder={platform === 'web' ? 'https://game.example.com/play' : 'https://play.google.com/store/apps/details?id=…'} /></label>
      <label>UTM source <Input name="utm_source" required maxLength={100} placeholder="newsletter" /></label>
      <label>UTM medium <Input name="utm_medium" maxLength={100} placeholder="email" /></label>
      <label>UTM campaign <Input name="utm_campaign" required maxLength={100} placeholder="launch" /></label>
      <Button type="submit" variant="primary">Build link</Button>
    </form>
    {error && <p role="alert">{error}</p>}{link && <Copy text={link} />}
  </Panel>;
}

function Setup({ projectId }: { projectId: string | number }) {
  const { publicUrl, pluginId } = usePlugin();
  const origin = publicUrl.replace(/\/+$/, '');
  const api = origin + '/api/projects/' + projectId + '/plugins/' + pluginId;
  const player = { player_id: 'player-123', platform: 'web', build: '1.0.0' };
  const receipt = { player_id: player.player_id, platform: player.platform, event_ids: ['event-123'] };
  const exposure = { player, experiment_key: 'first_match_hints', variant: 'treatment' };
  const routes = [
    { path: '/config/evaluate', label: 'Evaluate remote configuration', request: player, response: '200 — revision, values and experiment assignments.' },
    { path: '/events/receipts', label: 'Confirm gameplay event delivery', request: receipt, response: '200 — array of received event IDs (up to 32 supplied IDs).' },
    { path: '/sessions/receipts', label: 'Session receipts', request: receipt, response: '200 — same receipt contract as /events/receipts.' },
    { path: '/experiments/expose', label: 'Record experiment exposure', request: exposure, response: '204 — accepted exposure.' },
    { path: '/experiments/expose/ack', label: 'Record exposure with acknowledgement', request: exposure, response: '200 — {"accepted": true}.' },
  ];
  return <div className="gg-stack">
    <Panel title="Sentry SDK" hint="Initialize the Sentry SDK with the project DSN and enable logs.">
      <Copy text={origin + '/api/' + projectId + '/envelope/'} />
      <p className="gg-note">The Godot adapter (godot/game_growth.gd) maintains the player ID, session ID and a persistent outbox until Rustrak confirms receipt. In Logs, filter by <code>telemetry.source:gameplay</code>.</p>
      <p className="gg-note">For virtual currency, send <code>earn</code> and <code>expense</code> with the standard gameplay fields plus currency, positive amount, resulting balance, category and subcategory. Record successful transactions only.</p>
    </Panel>
    <Panel title="Plugin API" hint="Public game routes use the DSN public key in the X-Rustrak-Key header and accept JSON.">
      <pre>{'Content-Type: application/json\nX-Rustrak-Key: <DSN public key>'}</pre>
      <p className="gg-note">Platform values: <code>android</code>, <code>web</code>, <code>editor</code>, <code>ios</code>, <code>windows</code>, <code>macos</code>, <code>linux</code>, <code>bsd</code>, <code>visionos</code>.</p>
      <div className="gg-api-routes">
        {routes.map(route => <section key={route.path} className="gg-api-route">
          <h3>{route.label}</h3>
          <code>POST {route.path}</code>
          <Copy text={api + route.path} />
          <details className="gg-example"><summary>Request JSON</summary>
            <pre aria-label={route.label + ' request example'}>{JSON.stringify(route.request, null, 2)}</pre>
          </details>
          <p className="gg-note">{route.response}</p>
        </section>)}
      </div>
      <p className="gg-note">Fetch remote config at startup and use local defaults when unavailable. Record an experiment exposure only when its assignment affects gameplay.</p>
    </Panel>
    <Panel title="Finance API" hint="Submit verified purchases, refunds, ad revenue and spend from your backend.">
      <Copy text={api + '/finance'} />
      <p className="gg-note"><code>POST /finance</code> requires a Bearer project token with Game finance create permission. Keep the token on your backend.</p>
    </Panel>
  </div>;
}

function ReportContent({ tab, data, currency, select, drill }: {
  tab: Tab; data: Report; currency: string; select: (tab: Tab) => void; drill: (campaign: Campaign) => void;
}) {
  const net = data.finance.purchases + data.finance.ads - data.finance.refunds;
  if (tab === 'Campaigns') return <Campaigns rows={data.campaigns} currency={currency} drill={drill} />;
  if (tab === 'Retention') return <div className="gg-stack">
    <FigureStrip className="gg-metrics">
      <Metric label="Day 1" value={pct(data.d1)} detail="Returned the next UTC day" />
      <Metric label="Day 7" value={pct(data.d7)} detail="Returned on the seventh UTC day" />
      <Metric label="Day 30" value={pct(data.d30)} detail="Returned on the thirtieth UTC day" />
    </FigureStrip>
    <Panel title="First-session cohorts" hint="Percentages include only cohorts whose return day has finished. Use the 90-day view for D30.">
      <Table columns={['Cohort date', 'New players', 'D1', 'D7', 'D30']}
        rows={data.cohorts.map(row => [row.day, count(row.players), ...[row.d1, row.d7, row.d30].map(value =>
          <span className="gg-heat" style={{ backgroundColor: value === null ? undefined : 'color-mix(in srgb, var(--chart-1) ' + (10 + value * 38) + '%, transparent)' }}>{pct(value)}</span>
        )])} empty="Cohorts appear after the first gameplay session." />
    </Panel>
  </div>;
  if (tab === 'Progression') return <div className="gg-stack">
    <Funnel newPlayers={data.new_players} firstMatchPlayers={data.first_match_players} />
    <Panel title="Progression by category">
      <Table columns={['Category', 'Starts', 'Completions', 'Failures']} rows={data.levels.map(row =>
        [row.level, count(row.started), count(row.completed), count(row.failed)])} empty="No progression events in this period." />
    </Panel>
  </div>;
  if (tab === 'Devices') return <Panel title="Device and build breakdown" hint="Top 50 combinations. A player can count under multiple device or build combinations.">
    <Table columns={['Platform', 'Device', 'OS', 'Browser', 'Build', 'Players', 'Sessions']}
      rows={data.devices.map(row => [platformLabel(row.platform), row.device || '—', row.os || '—',
        row.browser || '—', row.build || '—', count(row.players), count(row.sessions)])} empty="Device information arrives with session starts." />
  </Panel>;
  if (tab === 'Revenue') return <div className="gg-stack">
    <FigureStrip className="gg-metrics">
      <Metric label="Net revenue" value={data.finance.records ? money(net, currency) : '—'} detail="Purchases + ads − refunds" />
      <Metric label="Campaign spend" value={money(data.finance.spend, currency)} detail="From recorded spend" />
      <Metric label="Period ROAS" value={pct(ratio(net, data.finance.spend ?? 0))} detail="Net revenue / spend in this window" />
    </FigureStrip>
    <Panel title="Revenue streams" hint={'Amounts are shown in ' + currency + '. Financial events are submitted by your backend.'}>
      <Table columns={['Stream', 'Amount']} rows={data.finance.records ? [
        ['Purchases', money(data.finance.purchases, currency)], ['Ad revenue', money(data.finance.ads, currency)],
        ['Refunds', money(data.finance.refunds, currency)], ['Paying players with IDs', count(data.finance.paying_players)],
        ['Purchase records', count(data.finance.purchase_records)],
      ] : []} empty="No finance records for this currency and period." />
    </Panel>
  </div>;
  return <div className="gg-stack">
    <FigureStrip className="gg-metrics">
      <Metric label="Active players" value={count(data.active)} detail={count(data.new_players) + ' new in this period'} />
      <Metric label="Day 1 retention" value={pct(data.d1)} detail={'Day 7 ' + pct(data.d7) + ' · Day 30 ' + pct(data.d30)} />
      <Metric label="Sessions" value={count(data.sessions)} detail={data.ended_sessions ? decimal.format(data.play_seconds / data.ended_sessions / 60) + ' min per ended session' : 'Awaiting session duration'} />
      <Metric label="Net revenue" value={data.finance.records ? money(net, currency) : '—'} detail={data.finance.spend === null ? 'Spend unavailable' : pct(ratio(net, data.finance.spend)) + ' period ROAS'} />
    </FigureStrip>
    {!data.sessions && <div className="gg-empty gg-start">
      <span>No sessions match this view.</span><Button type="button" onClick={() => select('Setup')}>Connect your game</Button>
    </div>}
    <div className="gg-split"><Activity trend={data.trend} /><Funnel newPlayers={data.new_players} firstMatchPlayers={data.first_match_players} /></div>
    <Panel title="Match engagement" hint="Players who completed a match and the total number of completions.">
      <div className="gg-pairs"><span><strong>{count(data.match_players)}</strong> {data.match_players === 1 ? 'player' : 'players'}</span><span><strong>{count(data.matches)}</strong> {data.matches === 1 ? 'match' : 'matches'}</span></div>
    </Panel>
  </div>;
}

export default function GameGrowth({ projectId }: PageProps<'project'>) {
  const [tab, select] = useState<Tab>('Overview');
  const { can } = usePluginPermissions();
  const [days, setDays] = useState('30');
  const [platform, setPlatform] = useState('all');
  const [currency, setCurrency] = useState('USD');
  const [campaign, setCampaign] = useState<Campaign | null>(null);
  const controlsTab = tab === 'Remote config' || tab === 'Experiments';
  const showGrowthFilters = tab !== 'Widgets' && tab !== 'Setup' && !controlsTab;
  const filters = { days, platform, ...(campaign ? { source: campaign.source, campaign: campaign.campaign } : {}) };
  const ctx = usePlugin();
  const report = useQuery({
    queryKey: pluginKeys.route(ctx, '/report', { ...filters, currency }),
    queryFn: ({ signal }) => pollAnalyticsJob<Report>(ctx, '/report/job', { filters: { ...filters, days: Number(days), currency } }, signal),
    enabled: showGrowthFilters,
    retry: false,
  });
  const reportContent = report.isError
    ? <p className="gg-empty" role="alert">{report.error.message}</p>
    : report.data ? <ReportContent tab={tab} data={report.data} currency={currency} select={select}
      drill={row => { setCampaign(row); select('Overview'); }} />
    : <p className="gg-empty" role="status">Loading report…</p>;
  return <main className="gg">
    <Tabs value={tab} onValueChange={value => select(value as Tab)}>
      <SettingsHeader title="Game Growth"
        tabs={<TabList aria-label="Game growth reports">{tabs.map(name => <RustrakTab key={name} value={name}>{name}</RustrakTab>)}</TabList>}
        actions={showGrowthFilters && <div className="gg-filters">
          <label>Period <select aria-label="Period" value={days} onChange={event => setDays(event.target.value)}>
            <option value="1">1 day</option><option value="7">Last 7 days</option>
            <option value="30">Last 30 days</option><option value="90">Last 90 days</option>
          </select></label>
          <label>Platform <select aria-label="Platform" value={platform} onChange={event => setPlatform(event.target.value)}>
            <option value="all">All platforms</option><PlatformOptions />
          </select></label>
          <label>Currency <select aria-label="Currency" value={currency} onChange={event => setCurrency(event.target.value)}>
            {['USD', 'EUR', 'GBP', 'CAD', 'AUD', 'JPY', 'BRL', 'INR', 'KRW', 'MXN'].map(code => <option key={code}>{code}</option>)}
          </select></label>
          <Button type="button" onClick={() => void report.refetch()} disabled={report.isFetching}>Refresh</Button>
      </div>} />
      <TabPanel key={tab} value={tab}>
        {showGrowthFilters && campaign && <div className="gg-selection">Campaign <strong>{campaignLabel(campaign)}</strong>
          <Button type="button" onClick={() => setCampaign(null)}>Clear filter</Button></div>}
        {tab === 'Setup' ? <Setup key={projectId} projectId={projectId} /> : controlsTab ? <LiveControls key={projectId} section={tab} /> :
          tab === 'Widgets' ? <Widgets key={projectId} projectId={projectId} /> :
          tab === 'Campaigns' ? <div className="gg-stack">
            {reportContent}
            <CampaignLinkBuilder />
            {can('finance', 'create') && <SpendForm currency={currency} />}
          </div> : reportContent}
      </TabPanel>
    </Tabs>
  </main>;
}
