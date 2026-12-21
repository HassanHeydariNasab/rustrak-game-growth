import { Button } from '@rustrak/ui';
import * as React from 'react';
import { useMemo } from 'react';
import {
  flexRender, getCoreRowModel, getPaginationRowModel, getSortedRowModel, useReactTable,
  type ColumnDef,
} from '@tanstack/react-table';
import { formatColumnLabel, formatSqlValue } from './sql-result-format';
import type { Cell, Result, ResultRow } from './sql-result';
import Pager from './pager';

const PAGE_SIZE = 25;

export default function ResultTable({ result }: { result: Result }) {
  const { columns, rows } = result;
  const definition = useMemo<ColumnDef<ResultRow>[]>(() => columns.map(({ name, type }) => ({
    id: name, accessorFn: row => type === 'json' ? formatSqlValue(row[name]) : row[name] ?? undefined,
    header: formatColumnLabel(name), cell: info => formatSqlValue(info.getValue() as Cell | undefined, type),
  })), [columns]);
  const table = useReactTable({
    data: rows, columns: definition,
    initialState: { pagination: { pageIndex: 0, pageSize: PAGE_SIZE } },
    getCoreRowModel: getCoreRowModel(), getSortedRowModel: getSortedRowModel(),
    getPaginationRowModel: getPaginationRowModel(),
  });
  return <>
    <div className="gg-scroll">
      <table className="gg-table">
        <thead>{table.getHeaderGroups().map(group => <tr key={group.id}>{group.headers.map(header => {
          const sort = header.column.getIsSorted();
          return <th key={header.id} scope="col" aria-sort={sort === 'asc' ? 'ascending' : sort === 'desc' ? 'descending' : 'none'}>
            <Button variant="ghost" size="xs" type="button" onClick={header.column.getToggleSortingHandler()}>
              {flexRender(header.column.columnDef.header, header.getContext())}{sort ? (sort === 'asc' ? ' ↑' : ' ↓') : ''}
            </Button>
          </th>;
        })}</tr>)}</thead>
        <tbody>{table.getRowModel().rows.map(row => <tr key={row.id}>{row.getVisibleCells().map(cell =>
          <td key={cell.id}>{flexRender(cell.column.columnDef.cell, cell.getContext())}</td>,
        )}</tr>)}</tbody>
      </table>
    </div>
    <Pager index={table.getState().pagination.pageIndex} size={table.getRowModel().rows.length}
      pageSize={PAGE_SIZE} next={table.getCanNextPage()} previous={() => table.previousPage()}
      forward={() => table.nextPage()} />
  </>;
}
