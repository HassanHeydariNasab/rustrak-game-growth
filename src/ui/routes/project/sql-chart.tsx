import * as React from 'react';
import {
  Bar, BarChart, CartesianGrid, Legend, Line, LineChart, ResponsiveContainer, Tooltip, XAxis, YAxis,
} from 'recharts';
import { formatColumnLabel, formatSqlValue } from './sql-result-format';
import type { Column, Result, ResultRow } from './sql-result';

const palette = ['#0c795e', '#3565cb', '#ad5c1c', '#8a4db5', '#397c8c', '#af3a63'];

export default function ResultChart({ result, display }: { result: Result; display: 'line' | 'bar' }) {
  const [label, ...columns] = result.columns;
  const series = columns.filter(column => column.type === 'number');
  if (!series.length) return <p className="gg-empty">Return a label column followed by at least one numeric column.</p>;
  const key = (column: Column) => (row: ResultRow) => row[column.name];
  const formatLabel = <Value,>(value: Value) => typeof value === 'string' ? formatSqlValue(value, label.type) : value;
  const axes = <>
    <CartesianGrid strokeDasharray="3 3" stroke="var(--gg-border)" />
    <XAxis dataKey={key(label)} tick={{ fill: 'var(--gg-muted)' }} tickFormatter={formatLabel} />
    <YAxis tick={{ fill: 'var(--gg-muted)' }} />
    <Tooltip labelFormatter={formatLabel} />
    {series.length > 1 && <Legend />}
  </>;
  return <div className="gg-sql-chart" aria-label={display === 'line' ? 'Query line chart' : 'Query bar chart'}>
    <ResponsiveContainer width="100%" height={230}>
      {display === 'line' ? <LineChart data={result.rows}>{axes}{series.map((column, index) =>
        <Line key={column.name} name={formatColumnLabel(column.name)} dataKey={key(column)} stroke={palette[index % palette.length]} dot={result.rows.length < 12} />,
      )}</LineChart> : <BarChart data={result.rows}>{axes}{series.map((column, index) =>
        <Bar key={column.name} name={formatColumnLabel(column.name)} dataKey={key(column)} fill={palette[index % palette.length]} />,
      )}</BarChart>}
    </ResponsiveContainer>
  </div>;
}
