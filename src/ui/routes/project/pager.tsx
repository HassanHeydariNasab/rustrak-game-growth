import * as React from 'react';

export default function Pager({ index, size, pageSize, next, previous, forward }: {
  index: number; size: number; pageSize: number; next: boolean; previous: () => void; forward: () => void;
}) {
  if (!index && !next) return null;
  return <div className="gg-widget-pager">
    <button type="button" disabled={!index} onClick={previous}>Previous</button>
    <small aria-live="polite">{size ? 'Rows ' + (index * pageSize + 1) + '–' + (index * pageSize + size) : 'No rows'}</small>
    <button type="button" disabled={!next} onClick={forward}>Next</button>
  </div>;
}
