import type { ReactNode } from 'react';

export default function Table({ columns, rows, empty, label = 'Scrollable report table' }: {
  columns: string[]; rows: ReactNode[][]; empty: string; label?: string;
}) {
  if (!rows.length) return <p className="gg-empty">{empty}</p>;
  return <div className="gg-scroll" tabIndex={0} aria-label={label}>
    <table className="gg-table">
      <thead><tr>{columns.map(column => <th key={column} scope="col">{column}</th>)}</tr></thead>
      <tbody>{rows.map((row, index) => <tr key={index}>{row.map((cell, column) =>
        <td key={column}>{cell}</td>
      )}</tr>)}</tbody>
    </table>
  </div>;
}
