<p align="center"><img src="docs/img/icon.png" width="96" alt=""></p>

# Falciot Niu

**Niu** (Navigable Insight Utility for databases) is a native database client for macOS. It opens PostgreSQL, MySQL,
MariaDB, SQL Server, SQLite, CSV, BigQuery, Redis, MongoDB, DuckDB, Business Central, OData, OpenAPI and Swagger, GraphQL APIs, Steampipe and Pawrly. It keeps connections as plain
files in a folder you choose: no Niu account or Niu telemetry.

**[Website](https://xjrcode.github.io/falciot-niu/)** · **[Download](https://github.com/xjrcode/falciot-niu/releases/latest)** · [Buy me a coffee](https://buymeacoffee.com/xjrcode)

[![Niu in 50 seconds: play the film](docs/video/readme.jpg)](https://xjrcode.github.io/falciot-niu/#video)

[Watch Niu in 50 seconds](https://xjrcode.github.io/falciot-niu/#video), without sound.

![Niu](docs/img/hero-light.png)

## Contents

- [Careful with your data](#careful-with-your-data)
- [Engines](#engines)
- [Rows](#rows)
- [Pivot tables and charts](#pivot-tables-and-charts)
- [Schema Map](#schema-map)
- [Structure](#structure)
- [SQL editor](#sql-editor)
- [MongoDB](#mongodb)
- [Global SQL™: one query, every database](#global-sql-one-query-every-database)
- [SQL over API: your APIs as tables](#sql-over-api-your-apis-as-tables)
- [Redis and queues](#redis-and-queues)
- [Backups and restores](#backups-and-restores)
- [Connections](#connections)
- [AI assistants (MCP)](#ai-assistants-mcp)
- [Look and feel](#look-and-feel)
- [Install](#install) · [Build it yourself](#build-it-yourself) · [Privacy](#privacy)

The [website](https://xjrcode.github.io/falciot-niu/) shows all of it with screenshots.

## Careful with your data

A database client can do real damage in one click, so Niu shows what is about to happen and waits.

- **Edits wait for review.** Every change to a row or a document is staged. Review Changes shows the exact
  statements, and a save runs in one transaction where the engine allows it.
- **Structure shows its SQL.** Columns, indexes, keys, triggers and views are changed from forms, and you read the
  SQL before it runs.
- **Restores look first.** A backup is only renamed into place when it is complete. A database that is not empty is
  inspected before a restore, and nothing is dropped unless you tick it.
- **Production asks twice.** Restoring into a connection tagged Production needs an explicit confirmation, and an AI
  assistant can only ever read it.

## Engines

Niu includes DuckDB. Steampipe and Pawrly use an existing installation or service.

| Engine | What you get |
| --- | --- |
| PostgreSQL | Tables, views, materialized views, functions, sequences, enum types, roles and replication slots |
| MySQL and MariaDB | Tables, views, functions and procedures, triggers, ENUM columns, users and privileges |
| SQL Server | Tables, views and triggers, with paging, filters and saving done the SQL Server way |
| SQLite | A database file opened directly, from Niu or from Finder, in SQLite's defensive mode |
| CSV | A file or a folder of `.csv`, `.tsv` and `.txt` files, queried with SQL and saved back to the file |
| BigQuery | Projects and datasets with a service-account key or your Mac's gcloud sign-in |
| Redis | Keys of every type with their TTL, a console, Bull and BullMQ queues. Works with Valkey |
| MongoDB | Collections as cards, as a tree, as JSON or as a table, with a shell, aggregations and indexes |
| DuckDB | Open a `.duckdb` file or leave the file blank for an in-memory session |
| Business Central | Microsoft Entra sign-in, API families, companies, entity sets and editable rows ([SQL over API](#sql-over-api-your-apis-as-tables)) |
| OData | OData v4 service root, XML `$metadata`, optional bearer token, filters and server paging |
| OpenAPI | Swagger 2 or OpenAPI 3 address (JSON or YAML): GET operations as read-only tables, optional bearer token and API base URL |
| GraphQL | Any GraphQL API with introspection: its lists as tables, objects as foreign keys, cursor paging ([SQL over API](#sql-over-api-your-apis-as-tables)) |
| Steampipe | The PostgreSQL endpoint of a Steampipe service and its plugin schemas |
| Pawrly | A local `pawrly.yaml` workspace or a server with the JSON v1 API |

Several databases of one server open side by side, and the tabs of every open connection stay in view together.

### Read-only sources

DuckDB, Steampipe and Pawrly join other sources in Global SQL. Use credentials with read access only.
A provider can call another service even when the query is a SELECT. Apply filters inside each block to reduce traffic.

- **DuckDB** opens files in read-only mode. Enable external access on that connection to read other files, for example
  `SELECT * FROM read_parquet('/path/sales.parquet')`. Enable it only for trusted queries. Niu's DuckDB has CSV, Parquet,
  JSON and httpfs built in and loads no other extensions: with external access on it reads `https://` and `s3://` URLs
  too (public objects, or credentials from the AWS_* environment variables; HTTPS is verified against
  `/etc/ssl/cert.pem`).
- **Steampipe** uses the plugins you configure. Run `steampipe service start --database-listen local` and use the
  connection details from `steampipe service status --show-password`. The usual port is 9193.
- **Pawrly 0.1.0** uses the installed `pawrly` CLI. Choose a trusted local `pawrly.yaml` and use a SELECT or WITH query.
  Niu runs the CLI in the workspace folder. For servers providing JSON at `/v1/tables` and `/v1/sql`, leave the file
  blank and enter the server URL and optional bearer token. A truncated response stops the query.

Business Central, OData and GraphQL APIs have their own section: [SQL over API](#sql-over-api-your-apis-as-tables).

## Rows

![Rows](docs/img/filters-light.png)

- A fast grid with a row panel beside it.
- Under the results, how long the query took (the exact milliseconds in its tooltip) and, in MongoDB, the size of
  what it brought.
- **Filters without typing SQL:** column, operator and value rows joined with AND or OR, raw SQL when you need it,
  and "Filter by This Value" from a right-click on a cell. A table's filters and sort are remembered.
- **Default sort:** by key ascending, descending (the newest first) or none, for every table without a sort of its
  own (Settings › Rows). A MongoDB find with an empty Sort follows it too.
- **Dates explain themselves:** rest the pointer on a date, in any grid or document, and a card says how long ago it
  was, the moment in UTC and in your Mac's time zone, and its timestamp; a click copies a line.
- **Foreign keys you can follow:** jump to the referenced row, or see the rows that point at this one.
- **Your columns:** choose which columns a table reads, drag titles to reorder them; both are remembered per table.
- **Export and import:** CSV, JSON and SQL INSERT out; CSV in, with a dry run before anything is written.
- **CSV numbers and dates as they are written:** `1.346,20`, `+275,00` or `615,40 EUR` are read as numbers, and each
  column can be set to text, number or date.
- **CSV files are saved in place,** keeping their delimiter, encoding, line breaks and header; Niu asks first if the
  file changed on disk.

## Pivot tables and charts

Under a table, a query's result or a Global SQL result, Pivot and Chart are two more views of the same rows.

- **Pivot:** several columns down and across, with one or several values: count, count of distinct, sum, average,
  lowest and highest. Dates group by day, month, quarter or year, a click on a title orders by it, and Colours shades
  each value by its size.
- **Chart:** the same summary as bars, lines, areas or a pie.
- **Drag over a table's chart** to mark a stretch of it and make it the table's filter, or open it as SQL.
- **Large tables:** Summarise has the server do the GROUP BY over every row, and Open as SQL shows the statement.

![A line chart of a year of orders, with three months marked](docs/img/chart-light.png)

## Schema Map

A map of the tables and the foreign keys between them, for PostgreSQL, MySQL, MariaDB, SQL Server, SQLite and
BigQuery, and of the entities of Business Central, OData and GraphQL connections.

- **Focus or whole:** one table and its neighbours, up to three relations away, or the whole schema.
- **Relations you can follow:** a chosen table's relations light up and move from key to key, the rest turns grey.
- **Find Path:** the ways from one table to another, with the JOINs written out for SQL databases.
- **Export:** PDF, PNG, Mermaid, DBML, PlantUML and SQL.

It draws the foreign keys the database declares and does not guess the others.

![The Schema Map: the orders table, its relations in blue and the rest in grey](docs/img/schema-map-light.png)

## Structure

- Columns, indexes and keys, staged like row edits.
- Triggers, sequences and enum types, created, edited and dropped from a form.
- Auto-increment and identity: see the next value and change it, with a warning when it is too low.
- View definitions edited in the SQL editor.
- Table information (row counts, sizes, activity) from the catalog, never counted unless you ask.

## SQL editor

![SQL editor](docs/img/completion-light.png)

- **Completion from your schema:** tables, columns, aliases, functions and enum labels, matched at the start of a
  word, anywhere inside or as letters in order. Only the columns of the tables your query names are offered.
- **The statement that will run is marked** when the editor holds several (⌘↩ runs it).
- **Format** (⌘I) changes nothing but whitespace and the case of keywords.
- **History and saved queries** beside the editor, searchable.
- **Query log** (⌥⇧⌘C): the statements sent on every connection, filtered by connection, by who sent it or by text.

## MongoDB

![MongoDB](docs/img/mongo-cards-light.png)

A collection opens in four ways, switched with one control, sharing the same colours and staged edits:

- **Cards:** one card per document, its plain fields beside its objects and arrays, values written for reading.
- **Tree:** each value with its BSON type, any field pinned as a column, values edited in place.
- **JSON:** coloured Extended JSON with line numbers, folding and find.
- **Table:** sort from a header, flatten an object into columns, drill into an object or array at any depth, with a
  Row panel whose fields are edited in place.

![The card of a date](docs/img/dates-light.png)

Plus filters in shell syntax (`ObjectId('…')`, `ISODate('…')`, unquoted keys) with completion of field names and
operators, a query builder, a shell, aggregations, indexes, import and export (JSON, NDJSON, CSV), and copying a
collection from one server to another with every type, `_id` and index.

- **Texts that are JSON or YAML** open like an object in the cards.
- **A boolean is edited with true or false and a date with a date picker.**
- **Replica sets:** Niu follows the primary through an election; a write whose reply was lost is never sent twice.
- **While a request runs** its card shows the time and how much of the answer has arrived.

## Global SQL™: one query, every database

With two or more supported sources open, a Global SQL™ tab joins them in one query. Each block runs on its source
using SQL, MongoDB shell syntax, a GraphQL query or an OData GET. The final `SELECT` joins the results on your Mac.
Nothing to export, nothing to import.

Global SQL reads PostgreSQL, MySQL, MariaDB, SQL Server, SQLite, CSV, BigQuery, MongoDB and DuckDB, and every
[SQL over API](#sql-over-api-your-apis-as-tables) source: Business Central, OData, GraphQL, Steampipe and Pawrly.

![Global SQL: one query joining PostgreSQL, MySQL, MongoDB and a GraphQL API](docs/img/global-sql-light.png)

```sql
WITH
  clients AT @shop AS (      -- PostgreSQL
    SELECT id, name, email, country FROM customers
  ),
  invoices AT @billing AS (   -- MySQL
    SELECT customer_id, SUM(total) AS spent FROM invoices GROUP BY customer_id
  ),
  signups AT @events AS (    // MongoDB
    db.events.find({ kind: "signup" }, { _id: 0, user_id: 1, signed_at: 1 })
  ),
  web AT @store AS (         # GraphQL
    { orders(first: 250) { nodes { name customer { email } } } }
  )
SELECT c.name, c.country, s.signed_at, i.spent, COUNT(w.name) AS web_orders
FROM clients c
JOIN signups s ON s.user_id = c.id
LEFT JOIN invoices i ON i.customer_id = c.id
LEFT JOIN web w ON w."customer.email" = c.email
GROUP BY c.id
ORDER BY i.spent DESC
```

- **Name the database.** `name AT @alias AS ( … )` runs the block on that open database, in its own dialect. Aliases
  come from the connections' names and the tab's guide lists them; a block without one is a plain CTE.
- **MongoDB in shell syntax.** A block can be a `find`, `findOne`, `aggregate`, `countDocuments` or `distinct`,
  written as in the shell. Each top-level field becomes a column.
- **APIs in their own language.** A GraphQL block is a query, a Business Central or OData block a `GET` with its
  options, and a Steampipe or Pawrly block plain SQL over its tables.
- **Only the rows that match.** A block can filter by another one's values: with
  `WHERE id IN (signups.user_id)` in `clients`, the 200 people who signed up bring 200 customers, not the 5 million
  in the table. It is `{ $in: [signups.user_id] }` in MongoDB and `$filter=id in (signups.user_id)` in OData.
- **Joins that explain themselves.** Each JOIN says when one row matched several ("1 orders → up to 2 payments"), a
  `SUM` that counts a row twice because of it gets a warning, and so do keys that differ only in case or accents, which
  one click makes match.
- **Read once.** Each block's rows are kept until its text changes, so the final `SELECT` can be reworked without
  asking the sources again.

## SQL over API: your APIs as tables

> [!TIP]
> **APIs that read like a database.** Business Central, OData and GraphQL APIs open in Niu as tables you browse,
> filter, sort, follow and edit, their columns and links read from the API's own schema. Steampipe brings the APIs of
> cloud services and SaaS tools as SQL tables, and Pawrly the sources of its workspace. In a Global SQL™ tab a block
> reads each API in its own language, and the final `SELECT` joins it with any database or file you have open. No
> export, no sync job, no copy of the data.

![SQL over API: a public GraphQL API's countries opened as a table](docs/img/api-table-light.png)

```sql
WITH
  orders AT @store AS (    # GraphQL
    { orders(first: 250, query: "financial_status:paid") { nodes { name total { amount } customer { email } } } }
  ),
  ledger AT @erp AS (
    GET customers?$select=number,email,balanceDue&$filter=balanceDue gt 0
  )
SELECT o.name, l.number, o."total.amount", l.balanceDue
FROM orders o
JOIN ledger l ON l.email = o."customer.email"
```

- **Tables from the schema.** The `$metadata` of Business Central and OData, or a GraphQL API's introspection, gives
  the tables, columns, types, enum values and links. Small objects are flattened (`total.amount`); an object with an
  id is a link (`customer.id`) you follow to its row, and back through the parent's own list (a customer's orders).
- **The API does the work.** Filters and sorting become `$filter` and `$orderby`, or a GraphQL list's `query` search
  (`status:active created_at:>2026-01-01`) and `sortKey`. Pages follow the server's own paging (`@odata.nextLink`,
  GraphQL cursors) and ask only for the columns on screen.
- **Edits, reviewed first.** Business Central rows are saved with their ETag and kept in Change History. A GraphQL
  API's rows can be edited, added and deleted once you turn on **Allow mutations** in the connection (never on one
  tagged production), when the API has mutations named after the type (`productUpdate` or `updateProduct`,
  `…Create`, `…Delete`): one mutation per row, listed in Review Changes, with the API's `userErrors` shown as the
  failure.
- **Global SQL blocks in the API's language.** A Business Central or OData block is a GET
  (`GET Products?$select=ID,Name&$filter=ID gt 10`), every page up to the row limit; a GraphQL block is a query, its
  rows the first list in the answer, its columns typed from the values. Blocks complete tables, options, fields,
  arguments and values from the API's schema, and the final `SELECT` completes the blocks' columns.
- **A console for GraphQL.** The connection's Console runs any query, with variables and completion: choosing a
  field writes its required arguments and braces, with the cursor where to type next. With mutations allowed it runs
  the mutations you type too, each after a confirmation.
- **Steampipe and Pawrly.** A Steampipe service's plugins (cloud accounts, GitHub, your SaaS tools) and a Pawrly
  workspace's sources show as schemas and tables, read-only, with SQL completion and Global SQL blocks.

![SQL over API: a GraphQL API and a stock count file joined in one query](docs/img/api-sql-light.png)

Connecting: **Business Central** signs in with Microsoft Entra and lets you pick the API family (the standard v2.0 or
your own) and the company. **OData** takes the service root without `/$metadata` and an optional bearer token; use
HTTPS, or HTTP on localhost. **GraphQL** takes the API's address and a token, sent as `Bearer` in `Authorization` or
in the header you name (such as `X-Access-Token`). Use credentials with no more access than you need, and filter
inside each block: an API may count every request.

## Redis and queues

Strings, hashes, lists, sets, sorted sets and streams with their TTL, and a console. Bull and BullMQ queues kept in
Redis get their own view and a queue board with each queue's completed, active, pending and failed jobs, refreshed
every few seconds, with retry, promote and clean.

## Backups and restores

PostgreSQL, MySQL, MariaDB, SQLite and MongoDB, with Niu's own engine (it works through SSH tunnels and TLS with
nothing to install) or the official tools when they are on your Mac. A plain SQL file is read before it runs, and any
command outside a short list of harmless ones stops the restore until you decide.

## Connections

- **Environment tags** from Local to Production, a sidebar section per environment, and groups.
- **A `+` in the sidebar** creates tables, views, functions, users and collections.
- **SSH tunnels** through your Mac's own `ssh`: your config, aliases, ProxyJump, the agent and known_hosts work as in
  Terminal.
- **TLS, verified:** the server's certificate and name are checked; a self-signed server needs an explicit,
  per-connection opt-out.
- **Passwords:** encrypted, each bound to the server it was saved for, and by default kept out of the connection
  files so the data folder can live in a git repository.
- **Import** the connections you already have in TablePlus, DBeaver or Studio 3T.

## AI assistants (MCP)

Niu includes a local [Model Context Protocol](https://modelcontextprotocol.io/) server, off until you switch it on.
An assistant on your Mac can list connections, look at tables and run queries through Niu.

- Read-only unless you allow writes; connections tagged Production are always read-only.
- Loopback only, and every call needs a token that Niu generates.
- Connection details omit saved credentials. Query results can still contain secrets.
- Every statement it sends shows up in the query log with an MCP badge.
- Settings › MCP adds Niu to Claude Code or Codex in one click, and removes it again.

## Look and feel

Built with SwiftUI and AppKit. Light or dark, tabs on top or on the side (also from a tab's menu), a sidebar in three densities, one font for
data and another for code, and optional **Liquid Glass** panels (Settings › Appearance). English, Spanish and Catalan.

## Install

Download the `.dmg` (or the `.zip`) for your Mac from the [latest release](https://github.com/xjrcode/falciot-niu/releases/latest),
open it and drag Niu to Applications: `arm64` is for Apple silicon (M1 or later), `x86_64` for Intel. Requires macOS 26
or later.

Niu is signed with a Developer ID and notarised by Apple, so macOS opens it without a warning. Builds you make
yourself are signed ad hoc unless you pass a signing identity ([MECHANICS.md](MECHANICS.md), "Signing and notarization").

### Updates

Niu can update itself, with [Sparkle](https://sparkle-project.org): Niu › Check for Updates…, or once a day if you say
yes when Niu asks on its second launch (Settings › General changes it). Only a new version is offered, never a rebuild
of the one you have, and only a download signed with Niu's own update key is installed. Each
update is signed and notarised like the first download.
The update window lists what changed in that version and in every version since the one you have.

## Build it yourself

You need macOS 26 with Xcode 26 or later.

```bash
./build-app.sh
```

It builds for your own Mac's processor. `ARCH=x86_64 ./build-app.sh` builds the Intel app on an Apple silicon Mac, in
`build/x86_64/Niu.app`.

The build downloads DuckDB's pinned source release, verifies its SHA-256, compiles a small library from it, with OpenSSL
and curl built from their pinned releases for httpfs (about five minutes the first time, then reused), and signs it inside `build/Niu.app`.
For a standalone `swift build`, run `sh tools/duckdb.sh` first to enable DuckDB. Run the checks with

```bash
make test
```

How each part of the app behaves is written down in [MECHANICS.md](MECHANICS.md).

## Privacy

Niu has no account system, sync server, usage analytics or crash reporting. It encrypts saved passwords.
Connection YAML, history, logs and saved queries can contain sensitive data. Check folder permissions before
sharing or syncing files. An MCP client can send results to its AI provider.

Connections can send credentials, queries and edits to databases, APIs and identity providers. Plugins and
DuckDB queries with external access can contact other services. Their providers’ privacy policies apply.

Manual and optional daily update checks contact GitHub. GitHub sees your IP address and may receive your
language and the Niu and Sparkle versions. Checks and downloads can involve redirects to GitHub’s distribution
network. See [Updates](MECHANICS.md#updates) and [GitHub’s privacy statement](https://docs.github.com/en/site-policy/privacy-policies/github-general-privacy-statement).

## Support

Niu is free and open source. If it is useful to you, you can buy me a coffee:

[![Buy me a coffee](https://img.shields.io/badge/Buy%20me%20a%20coffee-FFDD00?style=for-the-badge&logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/xjrcode)

## Licence

[Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for the licences of the software Niu includes: Falciot Core, Sparkle, Yams and LibYAML, and DuckDB
with the libraries built into it, among them Apache Thrift, OpenSSL and curl. Falciot Niu is an
independent project, not affiliated with any of the database engines, companies or products mentioned on this page.

Global SQL™ was designed by xjrcode for Falciot Niu.\
Technical specification © 2026 xjrcode.\
[Safe Creative #2612187984264](https://www.safecreative.org/work/2612187984264-global-sql) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)

PostgreSQL is a trademark of the PostgreSQL Community Association of Canada. MySQL is a trademark of Oracle Corporation.
MariaDB is a trademark of MariaDB plc. SQL Server, Dynamics 365 Business Central and Microsoft Entra are trademarks of Microsoft Corporation. BigQuery is a trademark of Google LLC.
Redis is a trademark of Redis Ltd. MongoDB is a trademark of MongoDB, Inc. DuckDB is a trademark of the DuckDB Foundation. TablePlus is a trademark of TablePlus Inc.
DBeaver is a trademark of DBeaver Corp. Studio 3T is a trademark of 3T Software Labs. Claude is a trademark of Anthropic, PBC.
Apple, Mac and macOS are trademarks of Apple Inc. GitHub is a trademark of GitHub, Inc. All other names are the property of their
respective owners and are used only to describe compatibility.