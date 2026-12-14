# Changelog

What changed in each version of Niu. The section of the version being built is published as the notes of its release.

## 0.3.1

- **CSV files are saved.** Saving a CSV table's changes now writes them to its file, keeping its delimiter, encoding, line breaks and header. If the file changed on disk meanwhile, Niu asks before overwriting. "Save Back to CSV File" is gone: it is no longer needed.
- Opening a CSV file (from Finder or with Open File…) opens its table straight away.
- **Sections in the header.** Data / Structure / Info moved from the bottom bar to the tab's header.
- **Open With.** Finder offers Niu to open SQLite files (.sqlite, .sqlite3, .db, .db3) and CSV and TSV files.
- **Clearer zones.** The tab strip, a tab's header, the filter bar, the row panel's header and the bottom bar sit on a light grey band, apart from the grid and the fields, and the buttons and pop-ups on it are drawn as light keys.

## 0.3.0

### Tables

- **Filters are kept.** A table's filter rows, the Match all / Match any choice, the filter that was running and the sort are remembered per table of a connection and put back when the table is opened again, so its first page already comes filtered and sorted.
- **Filter from the grid.** Right-click a cell and choose "Filter by This Value" (or "Filter by These Values" with several rows selected). Right-click a column title for "Filter…", the same value filter, and Sort Ascending / Descending / Clear Sort.
- **Choose the columns a table reads.** The new Columns button in the bottom bar picks which columns are read and shown, with a search field and the table's order or A–Z. The choice is remembered per table.
- **Find a column faster.** The filter's column list has a search field and can be ordered as in the table or A–Z; the row panel has the same order control. The defaults are in Settings › Appearance › Column order.
- **Row panel.** Each field shows the grid's link marks (foreign key, referenced by) beside its menu, and a click follows them.
- Columns are wide enough for their link marks when a table opens, so short keys are no longer cut.
- A right-click outside the selection selects that row first, and "Copy Column Values" copies the selected rows only.
- A tab's title and subtitle can be selected and copied.

### Bull and BullMQ queues

- **Queue board.** A connection's queues on one screen, each with a bar of its completed, active, pending and failed jobs, refreshed every few seconds.
- The sidebar's job counts follow what a queue's tab and the board read, and what you remove.
- Narrower job columns, leaving the room to the failure reason.

### Connections

- Redis connections say they also work with Valkey.
