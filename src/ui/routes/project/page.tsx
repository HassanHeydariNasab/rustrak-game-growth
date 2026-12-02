import { useState, type FormEvent, type ReactNode } from 'react';
import { definePage, type PageProps, usePluginApi, usePluginMutation, usePluginPermissions, usePluginSettings } from '@rustrak/plugin/ui';
import './growth.css';
import LiveControls from './live-controls';
import Table from './report-table';
import Widgets from './widgets';

export const config = definePage({
  sidebar: { label: 'nav.growth', icon: 'performance', rank: 1 },
  requires: 'analytics:read',
});

type Retention = number | null;
type Campaign = { source: string; campaign: string; players: number; d1: Retention; d7: Retention; net: number; spend: number | null };
type Report = {
  today: number; active: number; new_players: number; sessions: number; ended_sessions: number;
  play_seconds: number; match_players: number; matches: number; d1: Retention; d7: Retention; d30: Retention;
  funnel: number[]; first_match_players: number;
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

function Panel({ title, detail, children }: { title: string; detail?: string; children: ReactNode }) {
  return <section className="gg-panel">
    <header><h2>{title}</h2>{detail && <p>{detail}</p>}</header>
    {children}
  </section>;
}

function Metric({ label, value, detail }: { label: string; value: ReactNode; detail: string }) {
  return <div className="gg-metric"><span>{label}</span><strong>{value}</strong><small>{detail}</small></div>;
}

function Activity({ trend }: { trend: Report['trend'] }) {
  const max = Math.max(1, ...trend.map(point => point.active));
  const [selected, select] = useState<string | null>(null);
  const point = trend.find(entry => entry.day === selected) ?? trend.at(-1);
  return <Panel title="Daily active players" detail="Unique players with a session start, grouped by UTC day.">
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

function Funnel({ funnel }: { funnel: number[] }) {
  const steps = funnel.length === 2 ? ['First session', 'First match completed'] : ['First session', 'Tutorial started', 'Tutorial completed', 'First match completed'];
  return <Panel title="Onboarding funnel" detail="New players who reached each step in order during the selected period.">
    <ol className="gg-funnel">{steps.map((step, index) => {
      const share = ratio(funnel[index], funnel[0]);
      const previous = index ? ratio(funnel[index], funnel[index - 1]) : null;
      return <li key={step}>
        <div><span>{step}</span><strong>{count(funnel[index])} · {pct(share)}</strong></div>
        <div className="gg-meter"><span style={{ width: (100 * (share ?? 0)) + '%' }} /></div>
        {index > 0 && <small>{previous === null ? '—' : pct(1 - previous) + ' drop-off from the previous step'}</small>}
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
  return <Panel title="Campaign scorecard" detail="Click a campaign to filter every report. ROAS compares revenue with spend in the selected period.">
    {!!rows.length && <div className="gg-actions"><button type="button" onClick={() => downloadCampaigns(rows, currency)}>Download CSV</button></div>}
    <Table columns={['Campaign', 'New players', 'D1', 'D7', 'Net revenue', 'Spend', 'Cost / new player', 'Period ROAS']}
      rows={rows.map(row => [
        <button className="gg-text-button" type="button" onClick={() => drill(row)}>{campaignLabel(row)}</button>,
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
  return <Panel title="Record campaign spend" detail="Enter spend for one campaign, platform, and UTC date. Use the same source and campaign values as the tagged links.">
    <form className="gg-form" onSubmit={save}>
      <label>Date <input name="day" type="date" required defaultValue={today()} max={today()} /></label>
      <label>Platform <select name="platform" aria-label="Platform"><option value="android">Android</option><option value="web">Web</option></select></label>
      <label>Source <input name="source" required maxLength={100} placeholder="newsletter" /></label>
      <label>Campaign <input name="campaign" required maxLength={100} placeholder="launch" /></label>
      <label>Amount ({currency}) <input name="amount" type="number" min="0.000001" step="0.000001" required /></label>
      <button className="gg-primary" disabled={submit.isPending} type="submit">{submit.isPending ? 'Saving…' : 'Record spend'}</button>
    </form>
    <p role="status">{message || (submit.isError ? 'Could not record spend. Check the fields and your project permissions.' : '')}</p>
  </Panel>;
}

function Copy({ text }: { text: string }) {
  const [message, setMessage] = useState('');
  return <div className="gg-copy"><input aria-label="Copyable value" readOnly value={text} onFocus={event => event.target.select()} />
    <button type="button" onClick={async () => {
      try { await navigator.clipboard.writeText(text); setMessage('Copied'); }
      catch { setMessage('Select and copy the field'); }
    }}>Copy</button><span role="status">{message}</span></div>;
}

function Setup({ projectId }: { projectId: string | number }) {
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
  return <div className="gg-stack">
    <Panel title="Connect your game" detail="Send the first session when the player reaches the game. Use the project DSN’s public key for gameplay events.">
      <Copy text={location.origin + '/api/' + projectId + '/envelope/'} />
      <p className="gg-note">The Godot adapter in the plugin source keeps a persistent player ID and retries queued events one at a time. Send a test session from each export and check Overview.</p>
      <p className="gg-note">Submit purchases, refunds, ad revenue and spend to the finance API with a project token that has Game finance permission. Keep this token on your backend.</p>
    </Panel>
    <Panel title="Campaign link builder" detail="Use a tagged URL for web or attach the same tags to the Google Play install referrer.">
      <form className="gg-form" onSubmit={build}>
        <label>Destination <select aria-label="Destination" value={platform} onChange={event => { setPlatform(event.target.value); setLink(''); setError(''); }}>
          <option value="web">Web game</option><option value="android">Google Play</option>
        </select></label>
        <label>Destination URL <input name="url" type="url" required placeholder={platform === 'web' ? 'https://game.example.com/play' : 'https://play.google.com/store/apps/details?id=…'} /></label>
        <label>UTM source <input name="utm_source" required maxLength={100} placeholder="newsletter" /></label>
        <label>UTM medium <input name="utm_medium" maxLength={100} placeholder="email" /></label>
        <label>UTM campaign <input name="utm_campaign" required maxLength={100} placeholder="launch" /></label>
        <button type="submit" className="gg-primary">Build link</button>
      </form>
      {error && <p role="alert">{error}</p>}{link && <Copy text={link} />}
    </Panel>
  </div>;
}

function ReportContent({ tab, data, currency, select, drill }: {
  tab: Tab; data: Report; currency: string; select: (tab: Tab) => void; drill: (campaign: Campaign) => void;
}) {
  const { can } = usePluginPermissions();
  const settings = usePluginSettings();
  const funnel = settings.data?.onboardingMode === 'first-match' ? [data.new_players, data.first_match_players] : data.funnel;
  const net = data.finance.purchases + data.finance.ads - data.finance.refunds;
  if (tab === 'Campaigns') return <Campaigns rows={data.campaigns} currency={currency} drill={drill} />;
  if (tab === 'Retention') return <div className="gg-stack">
    <div className="gg-metrics">
      <Metric label="Day 1" value={pct(data.d1)} detail="Returned the next UTC day" />
      <Metric label="Day 7" value={pct(data.d7)} detail="Returned on the seventh UTC day" />
      <Metric label="Day 30" value={pct(data.d30)} detail="Returned on the thirtieth UTC day" />
    </div>
    <Panel title="First-session cohorts" detail="Percentages include only cohorts whose return day has finished. Use the 90-day view for D30.">
      <Table columns={['Cohort date', 'New players', 'D1', 'D7', 'D30']}
        rows={data.cohorts.map(row => [row.day, count(row.players), ...[row.d1, row.d7, row.d30].map(value =>
          <span className="gg-heat" style={{ backgroundColor: value === null ? undefined : 'color-mix(in srgb, var(--gg-accent) ' + (10 + value * 38) + '%, transparent)' }}>{pct(value)}</span>
        )])} empty="Cohorts appear after the first gameplay session." />
    </Panel>
  </div>;
  if (tab === 'Progression') return <div className="gg-stack">
    <Funnel funnel={funnel} />
    <Panel title="Progression by category">
      <Table columns={['Category', 'Starts', 'Completions', 'Failures']} rows={data.levels.map(row =>
        [row.level, count(row.started), count(row.completed), count(row.failed)])} empty="No progression events in this period." />
    </Panel>
  </div>;
  if (tab === 'Devices') return <Panel title="Device and build breakdown" detail="Top 50 combinations. A player can count under multiple device or build combinations.">
    <Table columns={['Platform', 'Device', 'OS', 'Browser', 'Build', 'Players', 'Sessions']}
      rows={data.devices.map(row => [row.platform === 'web' ? 'Web' : 'Android', row.device || '—', row.os || '—',
        row.browser || '—', row.build || '—', count(row.players), count(row.sessions)])} empty="Device information arrives with session starts." />
  </Panel>;
  if (tab === 'Revenue') return <div className="gg-stack">
    <div className="gg-metrics">
      <Metric label="Net revenue" value={data.finance.records ? money(net, currency) : '—'} detail="Purchases + ads − refunds" />
      <Metric label="Campaign spend" value={money(data.finance.spend, currency)} detail="From recorded spend" />
      <Metric label="Period ROAS" value={pct(ratio(net, data.finance.spend ?? 0))} detail="Net revenue / spend in this window" />
    </div>
    <Panel title="Revenue streams" detail={'Amounts are shown in ' + currency + '. Financial events are submitted by your backend.'}>
      <Table columns={['Stream', 'Amount']} rows={data.finance.records ? [
        ['Purchases', money(data.finance.purchases, currency)], ['Ad revenue', money(data.finance.ads, currency)],
        ['Refunds', money(data.finance.refunds, currency)], ['Paying players with IDs', count(data.finance.paying_players)],
        ['Purchase records', count(data.finance.purchase_records)],
      ] : []} empty="No finance records for this currency and period." />
    </Panel>
    {can('finance', 'create') && <SpendForm currency={currency} />}
  </div>;
  return <div className="gg-stack">
    <div className="gg-metrics">
      <Metric label="Active players" value={count(data.active)} detail={count(data.new_players) + ' new in this period'} />
      <Metric label="Day 1 retention" value={pct(data.d1)} detail={'Day 7 ' + pct(data.d7) + ' · Day 30 ' + pct(data.d30)} />
      <Metric label="Sessions" value={count(data.sessions)} detail={data.ended_sessions ? decimal.format(data.play_seconds / data.ended_sessions / 60) + ' min per ended session' : 'Awaiting session duration'} />
      <Metric label="Net revenue" value={data.finance.records ? money(net, currency) : '—'} detail={data.finance.spend === null ? 'Spend unavailable' : pct(ratio(net, data.finance.spend)) + ' period ROAS'} />
    </div>
    {!data.sessions && <div className="gg-empty gg-start">
      <span>No sessions match this view.</span><button type="button" onClick={() => select('Setup')}>Connect your game</button>
    </div>}
    <div className="gg-split"><Activity trend={data.trend} /><Funnel funnel={funnel} /></div>
    <Panel title="Match engagement" detail="Players who completed a match and the total number of completions.">
      <div className="gg-pairs"><span><strong>{count(data.match_players)}</strong> {data.match_players === 1 ? 'player' : 'players'}</span><span><strong>{count(data.matches)}</strong> {data.matches === 1 ? 'match' : 'matches'}</span></div>
    </Panel>
  </div>;
}

export default function GameGrowth({ projectId }: PageProps<'project'>) {
  const [tab, select] = useState<Tab>('Overview');
  const [days, setDays] = useState('30');
  const [platform, setPlatform] = useState('all');
  const [currency, setCurrency] = useState('USD');
  const [campaign, setCampaign] = useState<Campaign | null>(null);
  const controlsTab = tab === 'Remote config' || tab === 'Experiments';
  const showGrowthFilters = tab !== 'Widgets' && tab !== 'Setup' && !controlsTab;
  const filters = { days, platform, ...(campaign ? { source: campaign.source, campaign: campaign.campaign } : {}) };
  const report = usePluginApi<Report>('/report', { ...filters, currency });
  return <main className="gg">
    <div className="gg-heading"><div><h1>Game Growth</h1><p>Track player activity, retention, and campaign performance.</p></div>
      {showGrowthFilters && <div className="gg-filters">
        <label>Period <select aria-label="Period" value={days} onChange={event => setDays(event.target.value)}>
          <option value="1">1 day</option><option value="7">Last 7 days</option>
          <option value="30">Last 30 days</option><option value="90">Last 90 days</option>
        </select></label>
        <label>Platform <select aria-label="Platform" value={platform} onChange={event => setPlatform(event.target.value)}>
          <option value="all">All platforms</option><option value="android">Android</option><option value="web">Web</option>
        </select></label>
        <label>Currency <select aria-label="Currency" value={currency} onChange={event => setCurrency(event.target.value)}>
          {['USD', 'EUR', 'GBP', 'CAD', 'AUD', 'JPY', 'BRL', 'INR', 'KRW', 'MXN'].map(code => <option key={code}>{code}</option>)}
        </select></label>
        <button type="button" onClick={() => void report.refetch()} disabled={report.isFetching}>Refresh</button>
      </div>}
    </div>
    <nav aria-label="Game growth reports" className="gg-tabs">{tabs.map(name =>
      <button key={name} type="button" aria-current={tab === name ? 'page' : undefined} onClick={() => select(name)}>{name}</button>
    )}</nav>
    {showGrowthFilters && campaign && <div className="gg-selection">Campaign <strong>{campaignLabel(campaign)}</strong>
      <button type="button" onClick={() => setCampaign(null)}>Clear filter</button></div>}
    {tab === 'Setup' ? <Setup projectId={projectId} /> : controlsTab ? <LiveControls section={tab} /> :
      tab === 'Widgets' ? <Widgets key={projectId} projectId={projectId} /> :
        report.isError ? <p className="gg-empty" role="alert">The report could not load. Try refreshing or check your project permissions.</p> :
          report.data ? <ReportContent tab={tab} data={report.data} currency={currency} select={select}
            drill={row => { setCampaign(row); select('Overview'); }} /> :
            <p className="gg-empty" role="status">Loading report…</p>}
  </main>;
}
