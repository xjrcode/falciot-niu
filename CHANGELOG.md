# Changelog

What changed in each version of Niu. The section of the version being built is published as the notes of its release.

## 0.8.1

- **Global SQL says what each JOIN did.** When one row matched several, a note beside the JOIN says so: "1 orders → up to 2 payments". The Joins button, under the result, lists the keys and how many rows each one matched.
- **A warning when a sum counts a row twice.** An order of 100 with payments of 60 and 40 is two rows after the JOIN, and `SUM(orders.total)` gives 200. Niu now says which sum, which rows and because of which block. It looks at the statement's own conditions and groups, so a sum that is right gets no warning.
- **Keys that differ only in case or accents.** Many databases take `Anna@example.com` and `anna@example.com` as equal, and the local join does not, so those rows were lost without a word. Now they are counted and shown, and Match Them makes them match, with `COLLATE AI_CI`, without reading the sources again.

## 0.8.0

- **Read only the rows that match.** In Global SQL a block can filter by another one's values: `WHERE id IN (signups.user_id)`, `{ $in: [signups.user_id] }` in MongoDB, `$filter=id in (signups.user_id)` in OData and Business Central, and `[signups.gid]` in GraphQL. Two hundred sign-ups bring two hundred customers instead of the whole table.
- **Tabs of every connection, together.** Going to another connection no longer hides the tabs of the one before. On top, each says which connection it is from; on the side, they are grouped by connection. Settings › Appearance › Tabs can still show only those of the connection on screen.
- **Niu for Intel Macs.** There are now two downloads: `arm64` for Apple silicon and `x86_64` for Intel, both for macOS 26 or later. The Intel app has been tested through Rosetta, not yet on an Intel Mac: if you have one, tell us how it goes.
- **Show All in MongoDB.** Beside Find, and under "No documents match", it takes the filter out and shows every document again.
- **A mistyped MongoDB collection is an error in Global SQL.** It said zero rows, as if nothing matched; now it says the collection does not exist and which ones do.

## 0.7.4

- **CSV numbers are read as they are written.** A column of amounts such as `-1.346,20`, `+275,00` or `615,40 EUR` is now a column of numbers: it sorts, adds up and draws charts. The table holds the plain number, and the file keeps its commas, thousands separators, signs and currency when a change is saved.
- **Say how a CSV is read.** The editor of a CSV connection has the decimal and thousands separators, and what each column is: detected, text, a number, or a date (day/month/year or month/day/year), with its first value and what it becomes. A column chosen as a number takes the number of each cell and lets the text around it through.
- **1.234 in a file with decimal commas is 1234.** It was read as 1.234 before.
- **Connect applies the changes to an open CSV.** The file is read again when its settings or its path changed; unsaved changes are asked about first.

## 0.7.3

- **Undoing a change no longer stops at 124.90 against 124.9.** The change history took the two as different amounts and showed a conflict when a number came back without its last zero. Dates in the change and query histories now follow the app's language.
- **The busy mark of a connection stops with its query.** The spinner beside a connection in the sidebar could keep turning after the query had ended.
- **A path is seen whole.** The Schema Map fits itself again when the list of paths opens or closes, so the list no longer covers the end of the path.
- **The website speaks Catalan and Spanish too,** and shows Niu in a 50-second film.

## 0.7.2

- **The names of a bar chart sit beside their bars.** On macOS 27 they were drawn over them, and with a legend under the chart names and bars overlapped. Each group now has a line of its own whatever the legend takes, and a long name is cut in the middle.
- **A colour for each series.** From the eighth series on, a chart used its colours again, and two series could look the same. There are twelve now, as many as a chart draws, chosen to be told apart in light and dark. The numbers over a pie's slices are black or white, whichever reads better on the slice.
- **Pivot colours are on by default.** The Colours button of a pivot's bar turns them off. They come on once for everyone with this version, also where they had been turned off before.

## 0.7.1

- **One movement on the Schema Map.** Choosing a table, or a path, draws its relations with a ring at the tip of each line, which pulls the others out behind it; when the line arrives they go on along it without a stop. Before, the lines were drawn first and the rings came out afterwards.
- **The map also moves while a table is dragged.** The lines draw themselves and the rings follow them as the table goes, instead of waiting until it is let go.

## 0.7.0

- **The Schema Map moves.** Choosing a table, or a path, draws its relations from the table they start at to the one they arrive at, and small rings then run along them the same way: from the column that holds the key to the one it references, or from a path's first table to its last. With the system's Reduce Motion on, nothing moves.
- **Only what is chosen keeps its colour.** The rest of the map, its tables and its relations, is left in grey while a table or a path is marked, also in an exported PDF or PNG. A click on the background brings everything back.
- **Pivot colours.** The Colours button of a pivot tints each cell by its value: the larger, the stronger, and in orange below zero. Off until it is pressed.
- **A colour for each database in Global SQL.** Each database a query reads has its colour: on its `@alias` in the editor, on the titles and cells of the columns that came from it, and in the Read from row above the result, where a click chooses another. A column made from several databases says which ones in its tooltip.
- **Totals from SQLite and CSV sort as numbers.** In Global SQL, a total or a count worked out inside a block of a SQLite database or a CSV file was kept as text, so the final statement put 60.9 above 539.9. It is a number now, and text such as `007` is still text.
- **SQL over API** is the new name of SQL by API, the kinds of connection that open an API as tables. Nothing else about them changes.

## 0.6.1

- **Export the Schema Map.** The map's header has an Export menu: a PDF or a PNG of the map as it is drawn, with the selected table and its relations marked, and its tables and relations as text in four languages: Mermaid, DBML, PlantUML and SQL (`CREATE TABLE` with its foreign keys). Every export is of what is on the map, the focused table and its reach, the whole schema or a path, and of all of it, not only the part the window shows. The image and each text can be copied instead of saved.
- The text exports bring the columns the map shows (Keys or All). With None, Mermaid and PlantUML give the tables' names alone, and DBML and SQL still bring the key columns, which their relations need. They work for an API's or Business Central's entities as for a database's tables.
- **The selected table's relations stand out.** Clicking a table draws its relations in blue and dims the others, so they can be followed where many cross.
- Closing a path brings the columns back: a path too big for its columns is shown as names alone, and the map stayed that small afterwards, with Keys and All seeming to do nothing. Choosing Keys or All now also makes the map big enough to show them, and the status bar says when a map is too small for columns.
- Both ends of Find Path can be cleared with the ✕ beside them.

## 0.6.0

- **Pivot and Chart.** Under a table's or a query's rows, beside the grid, two more views summarise them. Pivot groups by one or several fields down and across, with one or several values (count, count of distinct, sum, average, lowest, highest); dates group by year, quarter, month or day; a click on a title orders by it. Chart draws the same summary as bars, lines, areas or a pie, in the pivot's order. Resting the pointer on a group shows its card, a pie's slice with its percentage.
- **Summaries worked out by the server.** A table whose page holds part of its rows is summarised over every row, with the filter in use, by a GROUP BY the server runs when Summarise is pressed. Run as Pivot does the same for a query that only reads: it reads the first rows to know the columns and leaves the summary to the server. Open as SQL opens the GROUP BY statement in a query tab.
- **Mark a stretch of the chart.** Dragging over a chart's groups marks them: on a table, Filter adds the condition to the filter bar (between two dates, or the values marked); on a query, Open as SQL writes the statement with it.
- **Schema Map.** The sidebar's Schema Map row, or a table's Show in Schema Map, opens a map of a database's tables and what joins them. Focus shows one table and its neighbours, to the depth chosen; Whole Schema shows everything; Find Path gives the ways from one table to another, ranked, each end limited to the tables the other can reach, with the JOINs written out for SQL databases. Tables show their columns, their keys or their name alone. Business Central, OData and GraphQL connections are mapped from their metadata.
- **Queries show they are running.** A query tab covers its result with the time elapsed and a Cancel button while a statement runs, and many rows are summarised without holding the window.

## 0.5.2

- **SQL in Change History.** A statement that changes data, run from a query tab or by an MCP client, is kept in Change History, marked SQL or MCP, with the statement that ran. A single-table INSERT, UPDATE or DELETE keeps its rows as they were and as they became, read in the same transaction, so it can be restored like a change saved from a grid; other writes (scripts, structure changes, joins) keep the statement and its row count. Reads are not recorded.
- **Rows or statement only.** Settings › General › Change History › SQL statements chooses between restorable rows (the default) and the statement alone.

## 0.5.1

- **A clock on date fields.** In the Row panel a field holding a date has a clock before its menu: resting the pointer on it shows the date's card (how long ago or ahead, UTC, the Mac's time zone, seconds and milliseconds). The card's clock no longer points back, since a date can be ahead.
- **Show in Grid.** A Row panel field's menu scrolls the grid to its cell, puts it in the middle and rings it for a moment.
- **Fields that stay still.** The pointer passing over the Row panel no longer changes a field's colour or moves its text; a field being typed in shows an accent edge.
- **A date card only beside its date.** The grid's date card no longer appears if the pointer has already left the date.
- **A Global SQL example that runs on any API.** The first query's Business Central, OData or OpenAPI block uses a table and columns the API actually has.

## 0.5.0

- **New tabs.** Horizontal tabs share the width equally until they need to scroll, each with its symbol before the title, in the colour its kind has in the sidebar (Settings › Appearance › Tabs › Icons in colour turns them grey) and, with several databases open, its database after it, quieter, and the close button on hover. After them come the same buttons as with vertical tabs, in the same order and never scrolling away: Global SQL, then round buttons for the console, reload and the query log. Falciot Vola has the same tabs.
- **OpenAPI and Swagger documents as connections.** Give a Swagger 2 or OpenAPI 3 address (JSON or YAML) and each GET operation shows as a read-only table, in folders by tag: its path and query parameters are fields above the rows, pages follow the API's own paging, and an optional bearer token is sent. Niu remembers the operations: when the document changes it says what changed and asks before dropping the ones that left. When the API is not where the document says (behind a gateway, for example), the API base URL setting puts it right, and a 404 now names the address asked. A NestJS document behind a gateway finds its API below the gateway's prefix, and one with an empty server list uses its address's root.
- **The sidebar keeps its width.** Showing another connection no longer widens or narrows the sidebar: a long database, schema or company name in its footer is shortened instead.
- **Easier to open and close rows.** A sidebar row's arrow also answers a click just beside it, not only on the arrow itself.
- **Buttons that look enabled.** The MongoDB query builder's wand and the filter rows' − and + no longer look disabled, and the wand sits level with Find.

## 0.4.0

- **Four more sources for Global SQL.** Open DuckDB files, Steampipe services, Pawrly workspaces and OData v4 services in read-only mode. DuckDB is included in the app, compiled with only what Niu uses (CSV, Parquet and JSON files, and https:// and s3:// URLs through httpfs, with no extensions downloaded), so it adds about 28 MB instead of over 100.
- **Smoother scrolling across wide results.** Above 72 columns the grid renders the visible cells and a margin on either side. All columns remain available.
- **Faster with hundreds of columns.** In a 300-column result a vertical scroll step takes a third of the time it did (a row makes only the cells it shows), selecting a row with the Row panel open is about a third faster, and long texts and JSON in the Row panel draw in half the time.

- **Business Central as a connection.** A new row of connection kinds, SQL by API, has Business Central: its API families show as databases, its companies as schemas and its entity sets as tables. A table opens like a PostgreSQL one: the filter bar's rows become OData's `$filter`, the footer shows the total (`$count`), the time and the size read, and its arrows page as the server pages. Cells, rows added and rows deleted are saved as PATCH, POST and DELETE, each checked against the row's etag so nothing someone else changed is overwritten, several changes in one all-or-nothing `$batch`. The Row panel follows the `$metadata`'s relations both ways, Change History keeps what was saved and restores it, and enum values show as they read (`_x0020_` is a blank). The connection picks the API it opens first from the environment's list, and the key of a row others point at carries the Referenced by arrow. The connection can read from the read-only replica and add headers and query parameters of its own (`$schemaversion`, for example). It signs in with a Microsoft Entra app registration.
- **GraphQL APIs as tables.** A GraphQL connection reads any API that allows introspection: each list of its query root is a table, an object with an id is a link to its row and back from it (a customer's orders), and pages follow the API's cursors asking only for the columns shown. Filters use the list's search and sorting its sort key; a field the token may not read is left out instead of failing the page. Each GraphQL connection has a Console for queries with variables, and a GraphQL query works as a Global SQL block. Read-only unless you turn on Allow mutations: then the Console runs mutations after a confirmation, and the grid saves edits, new rows and deletions with each table's update, create and delete mutations, through Review Changes. The Console and GraphQL blocks complete fields, arguments, enum values and variables from the schema. A Global SQL block's columns take their type from the values, so numbers compare and sort as numbers.
- **Completion in every block.** Global SQL completes MongoDB blocks with their collections and fields, and knows the columns of GraphQL and MongoDB blocks in the final statement before they run. Pawrly and BigQuery offer a table's columns once the statement names it.
- **Global SQL reads Business Central.** A block on a Business Central connection is a GET, `WITH c AT @bc AS (GET customers?$filter=balance gt 0)`, and its rows join those of any database. Typing one completes the tables, options, columns, operators and values from the `$metadata`.
- **GraphQL pages follow the page menu.** A GraphQL table starts at the connection's Rows per page and its menu offers 25, 50, 100 and 250 rows, the most a GraphQL page reads; a page asks for exactly that, no longer capped by the connection's setting.
- **Columns a GraphQL API can't sort say so.** Their title's tooltip tells, the header menu's sort items are disabled, and a click on the title shows a notice and keeps the rows as they were, instead of an empty grid with an error.
- **GraphQL completion writes the braces.** Choosing a field adds its required arguments, an object's braces or a list's `first` and `nodes` with a couple of its fields, so the query runs as it is, and the cursor where to type next. A query with an empty `{ }` is stopped before it is sent, saying which field needs one.
- **The sort is shown under the grid.** A Sort button beside Columns shows the column and direction the rows are sorted by (a remembered sort too) and lists the columns that can be sorted, with the direction and Default Order. Columns whose type has no order (PostgreSQL json, SQL Server text, BigQuery arrays…) or that a GraphQL API can't sort are left out and marked in the header.
- **One box to show or hide all columns.** The Columns popover has the same select-all box as Change History, instead of two buttons.
- **No SQL button where there is no console.** Business Central and OData connections show Global SQL only; a GraphQL connection's button opens its Console.
- **An API's tables in a Tables folder.** With objects grouped by type, Business Central, OData and GraphQL connections list their tables in a Tables folder with their count, as databases do.
- **Return indents.** In the code editors a new line keeps the indent, indents inside an open bracket, and between `{` and `}` puts the closing brace on a line of its own.
- **Global SQL's first query for a GraphQL API runs.** The block it proposes reads one of the API's own lists with a few of its fields.
- **APIs with a depth limit open.** A GraphQL server that refuses the full introspection query for its depth is read with two shallower ones.
- **The SQL editor no longer leaves old text on screen.** After deleting lines, the area below the text is drawn again.
- **Faster on large data.** SQL completion after FROM in a catalog of 20,000 tables answers in 7 ms instead of 81; JSON pretty-print and minify are ten times faster; a CSV file loads twice as fast; a 20,000-row GraphQL page becomes rows three times faster; DuckDB results read 1.7 times faster (2.4 with lists and structs), and timestamps in seconds, milliseconds and nanoseconds show their values instead of NULL; PostgreSQL rows decode with fewer copies.
- **Harder to break.** Thirty-one attempts to break Niu with hostile input are now part of its tests, and what they found is fixed: a DuckDB result with a UUID column no longer closes the app, and time zones, lists, structs, maps and unions show their values instead of NULL; a GraphQL query pasted with thousands of nested braces no longer closes Global SQL; a mutation after a string with an escaped backslash or a block string is seen as one; a GraphQL error without a message and a server that repeats its last cursor are handled; an infinite number is not sent to a GraphQL API; and a connection file too long to be one (over 1,000 lines) is reported instead of holding the launch.
- Business Central: a `$metadata` with repeated or malformed names, or an OData page with a wrong count or next link, is refused instead of read half-way; its catalogue is looked up by name (falciot-core 0.2.1).
- **Licences.** NOTICE now has the licences of everything built into Niu's DuckDB: its bundled libraries, the httpfs extension, OpenSSL and curl.

## 0.3.9

- **Global SQL: one query over several databases.** With two or more databases open, a Global SQL tab joins them in one query, whatever their engine: each `WITH name AT @alias AS ( … )` block runs on its database in that database's own SQL (MongoDB in shell syntax) and the final SELECT joins the results. Run's menu runs the query again reading every database afresh. The results have the Row panel and sort by a click on a column title.
- **The completion list keeps a name typed in full.** In every SQL editor a short column typed whole (`no`) stays first in the list, and Return keeps it instead of putting in a longer column that contains it.
- **Edit the rows of a query from the Row panel.** Query results have the Row panel beside the grid. When the rows come from one table and the result includes its primary key, the fields can be edited: the changes go to Review Changes and are saved with ⌘S, as in a table tab. The grid of such a result is edited in place too, and rows can be deleted. Otherwise the panel says why the rows are read-only.
- **The query follows its grid.** A click on a column title of a query result writes that column into the query's ORDER BY and runs it again; dragging a column elsewhere moves it in the SELECT list (a `*` is written out as the column names). Undo takes the change back.
- **Change History.** Every row and document changed from the grids and document editors (inserted, edited, deleted) is kept, as it was and as it became, encrypted with your key. A new row first in each database of the sidebar (Saved Queries now comes first under the connection), and Show Change History on a table or collection, list the saves by date, connection, table and operation; choosing one shows each field before and after, with the old value struck through in red and the new one in green, as in Review Changes. The rows and fields ticked can be restored (deleted rows recovered) or their revert statement copied, and one button ticks or unticks them all; a restored change is marked as such and links to the changes that restore it: a restore checks first that nothing changed the rows since, goes to Review Changes like any other change, and once applied the open tab of that table shows the rows as they are now. Settings › General keeps it 90 days by default (0: for ever) and clears it; it can be turned off for one connection. Statements run from query tabs are not recorded.
- **Undo in tables.** ⌘Z in a table's grid takes back the pending changes one by one, the latest first: an edited cell, an added row, a deleted row. Changes already saved are not undone (Change History restores those).
- **Review changes before saving** (Settings › General, off by default): ⌘S and Save Changes open Review Changes with the statements that will run, and Apply saves them. The very first save opens it anyway, with a note on how it works, and the first save the server keeps points at Change History in the sidebar.
- **No more freezes while a connection is busy.** The sidebar's busy mark no longer makes the whole sidebar lay out again on every query, which froze the window for a second or more with a long sidebar (picking roles, running queries); it now shows only for queries that take a moment.
- **Roles: privileges in every database.** PostgreSQL's Roles tab shows a role's privileges in every database of the server, a block each, and a Database picker narrows it to one; a role can be given USAGE or CREATE on a schema, or table privileges, in any of them, and the change goes to Review Changes for that database. Each schema checkbox now says what it grants. MySQL and MariaDB's Users tab does the same for database privileges.
- **The MongoDB shell helps you write.** As you type it offers the collections after `db.` (a name with `-` goes in as `db.getCollection('…')`, and inside `getCollection('` the names are offered too), each collection's methods with their brackets, the cursor's `.sort()` `.limit()`…, and inside a filter, projection, sort, update or pipeline the collection's own fields (dotted paths, read from its newest documents), operators and stages, `'$field'` references included. Errors say what to write instead: `db.some-name` suggests `db.getCollection('some-name')`, an unknown method lists the ones that exist and the nearest one, a stray `;`, SQL or a variable is named as such.
- **MongoDB shell results are no longer cut at 50 without a word.** A find or an aggregate without `.limit()` brings the first 50 (Settings › MongoDB documents, or the menu under the results) and, when there may be more, a bar offers Load More and Show All.
- MongoDB shell: a click on a column title of the Table view sorts its documents, and an ObjectId's cell shows the date it was made when the pointer rests on it, in the shell and in a collection's Table view.
- MongoDB's Filter by This Value adds its condition to the filter already there instead of replacing it.
- **Reset Tips** in Settings: the first-time steps (the first save through Review Changes, the pointer to Change History, Global SQL's explanation and glowing button) show again.
- Fixed a long value in the Row panel drawn at the height it had in the previous tables' font after changing the font.
- Connecting clears the sidebar's search, so a search left in the field no longer hides some of the connection's databases.
- Fixed columns left as narrow as their titles when the grid first had no rows (an empty page, a filter that found nothing) and the rows came later.
- Liquid Glass: tabs scrolled to an end no longer run past the edges of the tab strip's panel.

## 0.3.8

- **MongoDB filters complete by type.** After a date field the list offers today, yesterday, tomorrow and now and writes the date; after a boolean, true and false. Operators show their own sign (`=` `≠` `>` `≥` `<` `≤` `∈`), are found by plain words (`equal`, `igual`, `mayor`) and are written whole, with the cursor inside.
- **Dates by name in SQL too.** The editor offers them after a compared date column, and in the filter bar and the MongoDB query builder `today` is a value of its own, read each time the filter runs.
- **JSON and code in livelier colours**, the same as Falciot Vola's: the JSON view, the cards, the MongoDB filters and the SQL editor.
- **Translucent sidebar.** Settings › Appearance › Sidebar › Translucent sidebar lets the desktop show, blurred, behind the sidebar. Off by default.
- Liquid Glass: with Glass panels on, the sidebar is a floating panel too, with rounded corners and no line between it and the content.
- Fixed the MongoDB cards keeping the other theme's text colours after switching between light and dark.
- Fixed a crash that could happen when the completion list closed just after opening.
- Sidebar: the search field's text and the filter and + buttons are easier to read in dark mode.

## 0.3.7

- Faster grids with many columns: moving the pointer over the rows and scrolling a wide table do much less work.
- Grid: after dragging a column to another place every value stays under its own title, and a text cut short shows more of itself as soon as its column is made wider.

## 0.3.6

- **Default sort, in Settings.** Settings › Rows › Default sort sets the order of a table that has no sort of its own: by key ascending, by key descending (the newest first) or none. A MongoDB find with an empty Sort field follows it too, by `_id`.
- **While a MongoDB request runs** its card says, under the time, how much of the answer has arrived, so a slow server can be told from a large answer.
- A tab's context menu offers horizontal or vertical tabs, without opening Settings.
- MongoDB replica sets: Niu follows the primary through an election or its loss instead of failing or waiting; a read is tried again once, and a write whose reply was lost is never sent twice: the message says that the server may have applied it.
- Drivers: a connection that drops is recovered without repeating a statement that may have run; several corrections to catalog queries and to how values of SQLite, CSV, Redis, BigQuery and MongoDB are read; MongoDB passwords with special characters sign in with SCRAM-SHA-256.

## 0.3.5

- **Liquid Glass, if you like it.** Settings › Appearance › Liquid Glass › Glass panels turns the tab strip, each tab's header, the filter bar and the bottom bars into floating glass panels. Off by default.
- **MongoDB: a Cards view, and it is the first one.** Each document is a card: its plain fields at the left, its objects and arrays as a tree at the right, values written for reading (dates in your format with how long ago, `true` and `false` with a dot). A card opens whole with its texts wrapped; small objects show opened out by themselves. Open, Edit, Copy and Delete sit on a pill in the card's header and stay at the top while you scroll an open card. The view selector is now Cards, Tree, JSON, Table, and Settings › MongoDB chooses which one a collection opens with.
- **MongoDB: texts that are JSON or YAML show as what they hold.** In the cards such a text opens like an object, with `JSON` or `YAML` before its type.
- **MongoDB: the find completes.** The filter, projection and sort fields offer the field names of the documents on screen and the operators as you type. Return runs the find, ⇧↩ makes a new line and Tab goes to the next field. A query builder (the wand) writes the find from fields, operators and values.
- **MongoDB: a boolean is edited with true or false and a date with a date picker.** Edit as Text still takes any value in shell syntax.
- **MongoDB: the Table view has a Row panel**, with its fields editable in place.
- **Dates explain themselves.** Rest the pointer on a date, in the cards, the tree or any grid, and a small card says how long ago it was (or in how long it will be), the date in UTC and in your time zone, and its timestamp in seconds and milliseconds. A click on a line copies it.
- The time under the results reads in seconds from one second on (`11,08 s`), with the exact milliseconds in its tooltip. A MongoDB find also says the size of the documents it brought.
- Sidebar: a `+` button creates tables, views, functions, users and collections, and a double click on the Databases folder opens it.
- Queues: the state bars and the job cards follow Liquid Glass.

## 0.3.4

- **What's new, in the update window.** When an update is offered, its window lists the changes of that version and of every version since the one you have. This starts with the update after this one: the copy being replaced still hides the notes.

## 0.3.3

- **A query log for everything.** Window › Query Log of All Connections (⌥⇧⌘C) opens a small window with the statements sent on every connection, including what an MCP client runs on connections you have not opened. Filter by connection, by who sent it or by text.
- Settings › MCP: Claude Code no longer stays on "Needs Update" after updating it. Recent versions of Claude Code hide the token they hold, so Niu could never see that it was the current one.

## 0.3.2

- In the menus of referencing tables and referenced rows, the foreign key's name is a smaller grey line under the table, as in the Row panel. Places read `table.column`.
- MongoDB: the JSON and tree views have one fold button instead of two. It shows Expand All or Collapse All, whichever does something at that moment.
- **Smarter completion.** Names match what you type at the start of a word inside them (`customerName`, `customer_name`), anywhere inside, or as letters in order, the closest first. Only the columns of the tables your query names are offered, WITH queries count as tables with their own columns, and a subquery offers its own tables first.
- **The statement that will run is marked.** With several statements in the editor, the one ⌘↩ would run sits on a soft band that follows the cursor.
- Format (⌘I) leaves the cursor after the formatted text instead of selecting it.
- A statement inserted from the query history ends with `;` on a line of its own, and double-clicking an entry works every time.
- **Redis:** a connection is shown as made only once the server has answered. A server that drops a plain connection now fails the connection test too, with a note that it may require TLS.
- **Column order is kept.** Drag a column title to move it, and the table remembers that order with its filters and sort: it comes back when the table is opened again, also after quitting Niu. Right-click a column title and choose "Reset Column Order" to go back to the table's own order.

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
