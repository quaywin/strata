# strata — Modern Terminal Database Manager

[![CI](https://github.com/quaywin/strata/actions/workflows/ci.yml/badge.svg)](https://github.com/quaywin/strata/actions/workflows/ci.yml)
[![Build and Release](https://github.com/quaywin/strata/actions/workflows/release.yml/badge.svg)](https://github.com/quaywin/strata/actions/workflows/release.yml)
[![Elixir](https://img.shields.io/badge/Elixir-~%3E%201.18%20(OTP%2028)-purple.svg)](https://elixir-lang.org/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](#license)

**`strata`** is a standalone, keyboard-first **Database TUI & MCP Server** built on **Elixir/OTP** and **ExRatatui** (Rust Ratatui NIF). It combines multi-engine database management, Safe Mode protections, SSH tunneling, isolated query cancellation, a tabbed SQL workspace with real-time linting & local AI assistance, live Watch Mode, and a built-in JSON-RPC 2.0 MCP server in a single binary.

## ✨ Features

- **Multi-Engine, SSH & Safe Mode**: Native **PostgreSQL**, **MySQL / MariaDB**, and **SQLite** support with on-demand or `auto_connect` profiles, `~/.ssh/config` discovery, Erlang `:ssh` tunneling, `${VAR}` environment-variable secret resolution, and per-connection **Safe Mode** (`Standard`, `Confirm Writes`, `Read-Only`).
- **Isolated `:control` Channel & Cancellation**: Metadata refreshes and `ctrl+x` active-query cancellation (`pg_cancel_backend` / `KILL QUERY`) run on an isolated `:control` connection sharing the SSH tunnel so long queries never block the UI.
- **Dual-Mode Data Grid, ETS Offload & Staged Editing**: Smooth scrolling and viewport rendering over large datasets via chunked ETS storage, **Browsing Mode** vs cell-level **Select Mode**, inline editing, `NULL` assignment, row insert/delete staging, Safe Mode commit confirmation, and revert.
- **Live Watch Mode, Filter, Sort, Structure & Export**: Press `w` for coalesced live polling (plus `Postgrex.Notifications` `LISTEN` triggers on Postgres) with cell-level diff highlighting, interactive `Column / Operator / Value / Sort` filter bar, table structure view, and export to **CSV**, **JSON**, or **SQL `INSERT`**.
- **Tabbed SQL Editor, History, Explain & Fan-out**: Multi-tab workspace with undo/redo (`ctrl+z` / `alt+z`), clause-aware autocompletion, pure-Elixir linting, **Query History & Saved Bookmarks** (`ctrl+h` / `ctrl+b`), `EXPLAIN` hotspot highlighting (`ctrl+y`), and multi-database **Fan-out Queries**.
- **Local AI SQL Assistant**: Integrates with installed `claude`, `codex`, or `agy` CLIs in a right-hand chat drawer with schema-aware context, per-tab conversation history, and re-applicable SQL turns.
- **MCP Server (`strata mcp`) & LiveBridge IPC**: Built-in stdio **Model Context Protocol (JSON-RPC 2.0)** server with shared `Strata.Actions` tool registry and per-instance Unix domain sockets (`LiveBridge`) so external AI agents can query safely or drive running TUI windows.
- **Live Inspector & Universal Copy**: Right-hand Inspector drawer with JSON pretty-printing, 16-byte UUID decoding, and Hex/ASCII binary dumps, plus shift-free drag-to-select clipboard copy (OS clipboard + **OSC 52** for SSH/`tmux`).
- **Standalone & Self-Updating**: Packaged with **Burrito** (no Erlang/Elixir runtime required) with built-in GitHub Releases self-update (`strata update`).

## 🏗️ Architecture

```mermaid
graph LR
    App[Strata.Application] --> Stores[ETS & JSON Stores<br/>Config · SSH · Workspace · History · AI · DataStore]
    App --> Core[Strata.Core<br/>SafeMode · EnvResolver · QueryService · SchemaService]
    Core --> ConnSup[ConnectionSupervisor]
    ConnSup --> QueryCh[Worker :query]
    ConnSup --> CtrlCh[Worker :control · Cancel & Schema]
    QueryCh --> Tunnel[Shared SSH Tunnel]
    CtrlCh --> Tunnel
    QueryCh --> Adapters[Postgres / MySQL / SQLite]
    App --> TUI[Strata.UI.App · ExRatatui NIF]
    TUI --> LiveBridge[LiveBridge Unix Socket IPC]
    MCP[strata mcp · Stdio JSON-RPC 2.0] --> Actions[Strata.Actions Registry]
    Actions --> Core
    Actions --> LiveBridge
```

## 🚀 Installation

### Quick Install (Prebuilt Binary)

Prebuilt standalone binaries are published for **`macos_aarch64`** (Apple Silicon) and **`linux_x86_64`**:

```bash
curl -fsSL https://raw.githubusercontent.com/quaywin/strata/main/install.sh | sh

# Or pin a specific release tag:
# VERSION=v0.1.06 sh -c "$(curl -fsSL https://raw.githubusercontent.com/quaywin/strata/main/install.sh)"
```

### From Source & Release Builds

Requires **Elixir `~> 1.18`** and **Erlang/OTP 28+** (toolchain pinned in [`mise.toml`](mise.toml): Elixir `1.20.4`, OTP `28.5.0.7`, Zig `0.15.2`, Rust `1.91.0`):

```bash
git clone https://github.com/quaywin/strata.git && cd strata
mise install          # optional: install pinned toolchain
mix deps.get && mix compile
mix strata            # run TUI in development
mix test              # run test suite
```

Build a standalone binary into `burrito_out/` (requires Zig `0.15.2`, Rust, `xz`, `7z`):

```bash
MIX_ENV=prod mix release --overwrite

# Cross-compile Linux x86_64 musl:
TARGET_ARCH=x86_64 TARGET_OS=linux TARGET_ABI=musl BURRITO_TARGET=linux_x86_64 MIX_ENV=prod mix release --overwrite
```

## 🛠️ CLI, MCP & Updates

```bash
strata                           # Launch interactive TUI
strata mcp                       # Start stdio MCP JSON-RPC 2.0 server
strata --help                    # Show CLI help (-h)
strata --version                 # Print version (-v)
strata update --check            # Check for newer GitHub releases (--check-update)
strata update                    # Self-update standalone binary (--update)
strata update --version v0.1.10  # Update to a specific tag
```

In-app updates are also available under **Actions** (`?` or `ctrl+p`) → **Check for Updates**.

### MCP Server (`strata mcp`)

Point any MCP-compatible AI client (Claude Code, Cursor, Antigravity, etc.) at `strata mcp`:

```json
{
  "mcpServers": {
    "strata": {
      "command": "strata",
      "args": ["mcp"]
    }
  }
}
```

Exposed MCP tools via `Strata.Actions`:

- **Headless / Core DB**: `list_connections`, `list_tables`, `describe_table`, `run_query` (enforces read-only unless `confirm_writes: true` and permitted by profile), `explain_query`, `fanout_query`, `list_query_history`
- **Live TUI (`LiveBridge`)**: `list_tui_instances`, `get_active_context`, `apply_filter`, `open_sql_tab`, `set_active_sql`, `jump_to_cell`

## ⌨️ Keybindings

### Global & Workspace

| Key | Action |
| :--- | :--- |
| `1` / `2` / `3` | Switch to **Table View** / **SQL View** / **Schema Graph (ERD)** |
| `tab` / `shift+tab` | Cycle focus (`Sidebar` ↔ `Editor` ↔ `AI Panel` ↔ `Data Grid`) |
| `ctrl+t` / `ctrl+w` / `ctrl+←` `ctrl+→` | New / Close / Switch tabs |
| `ctrl+h` / `ctrl+x` | Open **Query History & Bookmarks** / Cancel active running query |
| `ctrl+o` | Toggle / focus **AI SQL Assistant** |
| `s` / `p` (`ctrl+d`) | Toggle **Table Structure** / **Right Inspector** |
| `?` / `ctrl+p` | Open contextual **Actions Menu** (includes **Fan-out Query**, **Watch**, **Updates**) |
| `ctrl+q` / `q×2` | Quit (outside Editor / AI Panel, with no modal open) |

### Sidebar, SQL Editor, AI Panel & Schema Graph

| Scope | Key | Action |
| :--- | :--- | :--- |
| **Sidebar** | `↑↓←→` / `enter` (`space`) / `/` | Navigate tree / Connect or open table / Filter tree |
| **Sidebar** | `r` / `u` / `c` / `o` / `g` | Refresh / Disconnect / Collapse all / Expand all / Open Schema Graph |
| **Sidebar** | `a` / `e` / `d` | Add / Edit / Delete connection profile |
| **SQL Editor** | `ctrl+enter` (`ctrl+r`) / `ctrl+y` | Execute query / Run `EXPLAIN` (with hotspot highlights) |
| **SQL Editor** | `ctrl+b` / `ctrl+k` / `alt+k` (`ctrl+u`) | Save query bookmark / Kill to line end / Clear editor |
| **SQL Editor** | `ctrl+z` / `alt+z` | Undo / Redo SQL edit |
| **SQL Editor** | `ctrl+space` / `tab` or `enter` | Trigger / Accept autocomplete (`esc` dismiss or focus grid) |
| **AI Panel** | `enter` / `alt+enter` (`ctrl+j`) | Send prompt / Insert newline |
| **AI Panel** | `↑` / `enter` (in history) / `ctrl+l` / `ctrl+f` | Browse turns / Apply turn SQL / Reset chat / Fix SQL error (`esc` back) |
| **Schema Graph** | `↑↓←→` (`hjkl`) / `pgup` `pgdn` · `[` `]` (`alt+arrows`) | Navigate table cards / Pan canvas |
| **Schema Graph** | `enter` (`space`) / `e` / `/` / `r` / `esc` | Open table / Toggle FK edges / Filter tables / Refresh / Back |

### Data Grid & Inspector

| Key | Action |
| :--- | :--- |
| `v` / `enter` / `space` | Enter **Select Mode** (`esc` or `v` returns to Browsing) |
| `↑↓←→` / `hjkl` / `home` `end` / `pgup` `pgdn` | Navigate or scroll (`s` toggles Structure, `g` opens Schema Graph, `ctrl+g` opens SQL tab) |
| `w` | Toggle live **Watch Mode** (polling / Postgres `LISTEN` + cell diff highlight) |
| `f` or `/` / `=` (`ctrl+f`) / `ctrl+l` | Open Filter & Sort bar / Filter by selected cell / Clear filter |
| `o` / `-` / `r` | Sort picker or sort active column / Clear sort / Refresh table |
| `e` / `i` / `d` (`delete`) | Inline edit (`ctrl+n` = `null`) / Insert blank row / Mark row for delete |
| `t` / `b` | Jump to FK target / Return from FK jump |
| `ctrl+s` / `ctrl+z` | Commit / Revert staged changes |
| `c` / `y` / `ctrl+v` / `ctrl+e` | Copy cell / Copy row (TSV) / Paste cell / Export (`CSV`, `JSON`, `SQL`) |
| `enter` (Select) / `p` (`ctrl+d`) | Open / Toggle **Inspector** (`[`/`]` & `,`/`.` scroll, `m` cycle format) |

**Terminal compatibility**: `1` / `2` / `3` switch views outside text inputs on all terminals (from SQL Editor or AI Panel, press `esc` first or open `ctrl+p` Actions; `ctrl+1/2/3` also work with `STRATA_KEYBOARD_ENHANCEMENT=true` or terminals forwarding `cmd+1/2/3`). On macOS, `alt+*` shortcuts (`alt+z`, `alt+k`, `alt+enter`, `alt+arrows`) require Option-as-Meta in your terminal; non-Alt fallbacks exist for clear (`ctrl+u`), AI newline (`ctrl+j`), graph pan (`pgup`/`pgdn` & `[`/`]`), and redo (`ctrl+p` → Redo SQL Edit).

**Mouse**: Click to focus, switch tabs, or load tables; double-click a grid cell to inspect it; scroll independently per pane; click-and-drag anywhere (without `Shift`) to copy screen text; click outside modals to dismiss.

## 📁 Storage & Environment

All local state is stored under `~/.strata/` (`0600` permissions on ETS & JSON files) with JSON profile backup at `~/.config/strata/profiles.json`:

- `config.db` / `ssh_profiles.db` — database & SSH profiles (`STRATA_CONFIG_PATH`, `STRATA_SSH_DB_PATH`)
- `ai_settings.json` / `workspace.json` — AI CLI settings & saved tabs/conversations (`STRATA_AI_SETTINGS_PATH`, `STRATA_WORKSPACE_PATH`)
- `query_history.json` — SQL history & saved query bookmarks (`STRATA_QUERY_HISTORY_PATH`)
- `sockets/` & `live.sock` — `LiveBridge` Unix sockets (`STRATA_LIVE_SOCKETS_DIR`, `STRATA_LIVE_SOCKET_PATH`)
- `strata.log` — runtime logs

Additional env flags: `STRATA_TUI=false` (disable TUI), `STRATA_CHECK_UPDATES=false` (skip startup update check), `STRATA_UPDATE_REPO` (override GitHub repo slug), and `STRATA_KEYBOARD_ENHANCEMENT=true` (enable Kitty keyboard protocol; off by default so macOS IMEs work cleanly).

## 🔒 Security & Connection Options

- **SSL / TLS (`ssl_mode`, `cacertfile`)**: Choose `disable`, `require` (encrypted, no CA check — e.g. self-signed dev DBs), `verify_ca`, or `verify_full` (default for legacy `ssl: true` profiles). Custom CA bundles can be set via `cacertfile` (supports `${VAR}` env placeholders).
- **SSH Tunnels**: Supports `~/.ssh/config` profiles, manual SSH credentials (including `passphrase` for encrypted private keys), automatic `SSH_AUTH_SOCK` agent fallback, and optional `strict_host_key: true` (`~/.ssh/known_hosts` verification; defaults to `false` for zero-friction first connects).
- **Query Timeouts (`query_timeout`)**: Configure per-profile timeout in milliseconds under profile `options` (default `30000` ms). Advanced `options` keys (`ssl_opts`, `timeout`, `query_timeout`, `connect_timeout`, `idle_interval`, `pool_size`) are preserved when editing profiles in the UI.
- **Credential Hygiene**: Profile files under `~/.strata/` and `~/.config/strata/` use `0600` file permissions and `0700` directory permissions, though passwords are stored plaintext unless referenced via `${ENV_VAR}` placeholders — **use `${VAR}` for production credentials**.

## 🧪 Live Integration Tests

Unit tests run offline by default (`mix test`). To run live integration tests against PostgreSQL 16, MySQL 8.4, and OpenSSH:

```bash
docker compose -f docker-compose.test.yml up -d --wait
mix test --include integration
docker compose -f docker-compose.test.yml down
```

## 📄 License

Distributed under the **MIT License**.
