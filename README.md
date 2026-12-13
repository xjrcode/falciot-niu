<p align="center"><img src="docs/img/icon.png" width="96" alt=""></p>

# Falciot Niu

**Niu** (Navigable Insight Utility for databases) is a native database client for macOS. It opens PostgreSQL, MySQL,
MariaDB, SQL Server, SQLite, CSV, BigQuery, Redis and MongoDB in one Mac app, and keeps your connections as plain
files in a folder you choose: no account, no cloud, no telemetry.

**[Website](https://xjrcode.github.io/falciot-niu/)** · **[Download](https://github.com/xjrcode/falciot-niu/releases/latest)** · [Buy me a coffee](https://buymeacoffee.com/xjrcode)

![Niu](docs/img/hero-light.png)

## What it does

- **Nine kinds of data in one window:** PostgreSQL, MySQL, MariaDB, SQL Server, SQLite, CSV files, BigQuery, Redis
  and MongoDB.
- **Browse and edit rows:** filters, sorting, paging, foreign keys you can follow, and changes staged for review
  before anything is written.
- **Structure:** tables, columns, indexes and constraints, changed with the SQL shown first.
- **SQL editor** with completion that knows your schema, formatting, history and saved queries.
- **MongoDB** as a tree, as JSON or as a table, with a shell, aggregations and indexes; copy a collection to another
  connection without exporting it. **Redis** keys of every type, a console, and Bull / BullMQ queues.
- **Backups and restores** that check before they write.
- **Connections, organised:** groups, environment tags, filter and sort, SSH tunnels through your Mac's own ssh, and
  verified TLS. Import the connections you already have in TablePlus, DBeaver or Studio 3T.
- **MCP server** so an AI assistant can read your data. It is off until you turn it on and never leaves your Mac.
- English, Spanish and Catalan.

The [website](https://xjrcode.github.io/falciot-niu/) shows all of it with screenshots.

## Install

Download the `.dmg` (or the `.zip`) from the [latest release](https://github.com/xjrcode/falciot-niu/releases/latest),
open it and drag Niu to Applications. Requires macOS 26 or later on Apple silicon.

The app is not signed with an Apple Developer ID, so macOS blocks it the first time. Open System Settings › Privacy &
Security and choose "Open Anyway", or run:

```bash
xattr -dr com.apple.quarantine /Applications/Niu.app
```

### Updates

Niu can update itself, with [Sparkle](https://sparkle-project.org): Niu › Check for Updates…, or once a day if you say
yes when Niu asks on its second launch (Settings › General changes it). Only a new version is offered, never a rebuild
of the one you have, and only a download signed with Niu's own update key is installed. Because Niu is signed ad hoc
rather than with a Developer ID, Sparkle removes the quarantine flag from the version it installs, so macOS should open
it without asking again (tested only on a copy that was never quarantined; if macOS does ask, use the steps above).

## Build it yourself

You need macOS 26 with Xcode 26 or later.

```bash
./build-app.sh
```

That leaves `build/Niu.app`. To run the checks:

```bash
make test
```

How each part of the app behaves is written down in [MECHANICS.md](MECHANICS.md).

## Privacy

No account, no analytics, no crash reporting. Connections are YAML files in a folder you choose, and saved passwords
are encrypted. Besides the databases you connect to, the only network traffic is the update check, and only if you
allow it: once a day, one request to GitHub carrying Niu's version and your language ([MECHANICS.md](MECHANICS.md),
"Updates").

## Support

Niu is free and open source. If it is useful to you, you can buy me a coffee:

[![Buy me a coffee](https://img.shields.io/badge/Buy%20me%20a%20coffee-FFDD00?style=for-the-badge&logo=buymeacoffee&logoColor=black)](https://buymeacoffee.com/xjrcode)

## Licence

[Apache License 2.0](LICENSE). Niu.app includes Sparkle, under the MIT licence: see [NOTICE](NOTICE). Falciot Niu is an independent project, not affiliated with any of the database engines
or products it works with.
