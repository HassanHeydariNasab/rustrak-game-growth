import type { Cell, Column } from './sql-result';

const numberFormat = new Intl.NumberFormat(undefined, { maximumFractionDigits: 4 });
const todayLabel = new Intl.RelativeTimeFormat(undefined, { numeric: 'auto' }).format(0, 'day');
const dateParts = [
  {},
  { day: 'numeric' },
  { day: 'numeric', month: 'short' },
  { day: 'numeric', month: 'short', year: 'numeric' },
] as const;
const calendarFormats = dateParts.map(parts => new Intl.DateTimeFormat(undefined, { ...parts, timeZone: 'UTC' }));
const timestampFormats = dateParts.map(parts => new Intl.DateTimeFormat(undefined, {
  ...parts, hour: 'numeric', minute: '2-digit',
}));
const acronyms = new Set(['api', 'dsn', 'id', 'ip', 'json', 'os', 'sql', 'url', 'utc', 'utm']);

function formatDatetime(value: string, type?: Column['type']): string {
  const dateOnly = type === 'datetime' && /^\d{4}-\d{2}-\d{2}$/.test(value);
  const timestamp = /^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?)(Z|[+-]\d{2}(?::?\d{2})?)?$/.exec(value);
  if (!dateOnly && !timestamp) return value;
  const zone = timestamp?.[3] ?? 'Z';
  const offset = /^[+-]\d{2}$/.test(zone) ? zone + ':00' : zone;
  const date = new Date(timestamp ? `${timestamp[1]}T${timestamp[2]}${offset}` : value);
  if (Number.isNaN(date.getTime())) return value;
  const today = new Date();
  const year = dateOnly ? date.getUTCFullYear() : date.getFullYear();
  const month = dateOnly ? date.getUTCMonth() : date.getMonth();
  const day = dateOnly ? date.getUTCDate() : date.getDate();
  const precision = year !== today.getFullYear() ? 3
    : month !== today.getMonth() ? 2
      : day !== today.getDate() ? 1 : 0;
  if (dateOnly && precision === 0) return todayLabel;
  return (dateOnly ? calendarFormats : timestampFormats)[precision].format(date);
}

export function formatColumnLabel(name: string): string {
  const words = name
    .replace(/([\p{Ll}\d])(\p{Lu})/gu, '$1 $2')
    .replace(/(\p{Lu})(\p{Lu}\p{Ll})/gu, '$1 $2')
    .replace(/[_-]+/g, ' ')
    .trim();
  return words.replace(/\p{L}[\p{L}\p{N}]*/gu, word =>
    acronyms.has(word.toLowerCase()) ? word.toUpperCase() : word[0].toLocaleUpperCase() + word.slice(1),
  ) || name;
}

export function formatSqlValue(value: Cell | undefined, type?: Column['type']): string {
  if (value == null) return '—';
  if (typeof value === 'string') return formatDatetime(value, type);
  if (typeof value === 'number') return numberFormat.format(value);
  if (typeof value === 'object') return JSON.stringify(value);
  return String(value);
}
