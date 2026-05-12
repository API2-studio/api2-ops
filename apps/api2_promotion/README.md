# `api2_promotion` Library

`api2_promotion` is the migration/promotion library in the umbrella.  
Its responsibility is moving versioned data from one environment/instance to another and enabling rollback.

## Purpose

Use this library when you need to:
- promote API2 data from one environment to another (`dev -> stage`, `stage -> prod`, etc.),
- migrate table data between instances,
- preserve undo history before writes,
- orchestrate cross-node data movement through distributed Elixir (`:rpc`).

## Module Overview

- `Api2Promotion`: public API for callers.
- `Api2Promotion.Coordinator`: promotion workflow and per-table orchestration.
- `Api2Promotion.Sync`: low-level export/import + snapshot logging.
- `Api2Promotion.Undo`: rollback from latest snapshot.
- `Api2Promotion.ChangeTracker`: change-event tracking and env drift reporting.
- `Api2Promotion.DatabaseSync`: full database sync with Postgres native tools.
- `Api2Promotion.Versioning`: create new version tables from existing env/version tables.

## Public API Reference

## `Api2Promotion`

File: [apps/api2_promotion/lib/api2_promotion.ex](/Users/admin/Downloads/api2_umbrella/apps/api2_promotion/lib/api2_promotion.ex)

### `promote(from_env, to_env, version, remote_node)`
- Delegates to `Coordinator.promote_env/4`.
- Starts a full environment promotion for tables in the requested version.
- Typical use: orchestrated migration from remote source node into local destination.
- Options (5th arg):
  - `schema_sync: true` to sync destination table DDL before importing data.
  - `schema_sync_dry_run: true` to preview DDL without executing it.
  - `schema: "public"` to select schema namespace.

### `export(table, env, version)`
- Delegates to `Sync.export/3`.
- Reads all rows from table `<table>_<env>_<version>`.
- Returns `{:ok, %{columns: [...], rows: [...]}}` or adapter error.

### `import(data, table, env, version, opts \\ [])`
- Delegates to `Sync.import/5`.
- Upserts input rows into `<table>_<env>_<version>`.
- If `opts` includes `log_undo: true`, captures snapshot before writes.

### `rollback(table, env, version)`
- Delegates to `Undo.rollback/3`.
- Restores from the most recent `promotion_logs` snapshot for that destination/env/version.
- Returns `{:ok, %{table, env, version, restored_rows, snapshot_at, snapshot_id}}` or `{:error, reason}`.

### `rollback_to(table, env, version, selector)`
- Delegates to `Undo.rollback_to/4`.
- Restores a specific snapshot for that destination/env/version.
- Supported selectors:
  - `:latest`
  - `{:log_id, id}`
  - `{:at, datetime}` (`DateTime`, `NaiveDateTime`, or ISO8601 string)
- Returns `{:ok, %{table, env, version, restored_rows, snapshot_at, snapshot_id}}` or `{:error, reason}`.

### `track_change(table, env, version, opts \\ [])`
- Delegates to `ChangeTracker.record_change/4`.
- Records a change event used for drift detection.
- Useful after writes in `dev` (or any env).
- Options:
  - `:change_type` (default `"manual"`)
  - `:source` (default `"api2_promotion"`)
  - `:details` (default `%{}`)

### `env_status(left_env, right_env, version)`
- Delegates to `ChangeTracker.env_status/3`.
- Returns per-table comparison including:
  - change count per env,
  - last change time per env,
  - `ahead` marker (`left_env`, `right_env`, or `"even"`).

### `sync_database(opts)`
- Delegates to `DatabaseSync.sync/1`.
- Uses `pg_dump` + `pg_restore` to sync full database objects.
- Required opts:
  - `source_db_url`
  - `dest_db_url`
- Optional opts:
  - `mode: :full | :schema_only` (default `:full`)
  - `include_globals: true | false` (roles/tablespaces via `pg_dumpall --globals-only`)
  - `dry_run: true | false` (show commands only)

### `create_version(env, from_version, to_version, opts \\ [])`
- Delegates to `Versioning.create_version/4`.
- Clones `<table>_<env>_<from_version>` into `<table>_<env>_<to_version>` using `LIKE ... INCLUDING ALL`.
- Optionally copies data (default `true`).
- Registers `table_meta` for the new version.
- Options:
  - `tables: ["users", ...]` to restrict table set.
  - `copy_data: true | false` (default `true`).
  - `if_exists: :error | :replace | :skip` (default `:error`).
  - `schema: "public"` (default).

## `Api2Promotion.Coordinator`

File: [apps/api2_promotion/lib/api2_promotion/coordinator.ex](/Users/admin/Downloads/api2_umbrella/apps/api2_promotion/lib/api2_promotion/coordinator.ex)

### `promote_env(from_env, to_env, version, remote_node)`
- Logs promotion start.
- Pulls source table list from `remote_node` via:
  - `:rpc.call(remote_node, __MODULE__, :list_tables_for_env, [from_env, version])`
- For each table:
  - calls remote `Sync.export/3`,
  - imports locally through `Sync.import/5` with `log_undo: true` and `from_env`.
- Captures per-table success/failure results and returns a summary map.
- Returns `{:ok, summary}` when all tables succeed, otherwise `{:error, summary}`.
- If `schema_sync: true`, runs schema sync per table before data transfer.

### `list_tables_for_env(env, version)`
- RPC helper intended to run on remote node.
- Calls `Api2Core.TableMeta.tables_for_env_version(env, version)`.
- Wraps result in `{:ok, tables}`.

## `Api2Promotion.Sync`

File: [apps/api2_promotion/lib/api2_promotion/sync.ex](/Users/admin/Downloads/api2_umbrella/apps/api2_promotion/lib/api2_promotion/sync.ex)

### `export(table, env, version)`
- Builds physical table name: `#{table}_#{env}_#{version}`.
- Executes `SELECT *` via `Ecto.Adapters.SQL.query/3`.
- Returns normalized map with columns and rows.

### `import(data, table, env, version, opts \\ [])`
- Builds target table name from `table/env/version`.
- Optional pre-write snapshot + promotion log when `log_undo: true`.
- Validates table/column identifiers and row shape.
- Runs the entire import in a DB transaction.
- Iterates each row and runs parameterized `INSERT ... ON CONFLICT (id) DO UPDATE`.
- Returns `{:ok, row_count}`.

## `Api2Promotion.SchemaSync`

File: [apps/api2_promotion/lib/api2_promotion/schema_sync.ex](/Users/admin/Downloads/api2_umbrella/apps/api2_promotion/lib/api2_promotion/schema_sync.ex)

### `sync_table_schema(table, from_env, to_env, version, remote_node, opts \\ [])`
- Pulls source schema DDL via RPC and applies it on destination table.
- Best-effort sync includes:
  - columns/defaults/nullability,
  - constraints,
  - indexes,
  - trigger functions,
  - triggers.
- Returns `{:ok, %{applied_count: n}}` or `{:ok, %{dry_run: true, statements: [...]}}`.

## `Api2Promotion.DatabaseSync`

File: [apps/api2_promotion/lib/api2_promotion/database_sync.ex](/Users/admin/Downloads/api2_umbrella/apps/api2_promotion/lib/api2_promotion/database_sync.ex)

### `sync(opts)`
- Full database sync path for PostgreSQL using native tooling.
- Covers broad object surface area in DB dump/restore:
  - tables, constraints, indexes, triggers, functions, views, sequences, data.
- With `include_globals: true`, also syncs global objects (roles/tablespaces) via `pg_dumpall`.

## Internal Helpers (`Sync`)

### `get_snapshot(table_name)`
- Reads full current table content for undo snapshot.

### `log_undo_snapshot(table, env, version, snapshot)`
- Inserts row into `promotion_logs` with:
  - destination env (`to_env`),
  - version,
  - timestamp,
  - serialized snapshot.

### `update_clause(columns)`
- Builds SQL update expression for all non-`id` columns.

### `quote_identifier/1`
- Escapes SQL identifiers safely for dynamic table/column names.

### `build_table_name/3`
- Builds and validates physical table name (`table_env_version`).

### `validate_columns/1` + `validate_rows/2`
- Enforce deterministic and safe import payload shape before writes.

## Current Known Gaps

1. Runtime repo configuration (database URL/credentials/pool) still needs environment-specific setup.
2. Test coverage for promotion + rollback paths is still needed.

## MCP App Surface

This app now exposes a promotion-focused MCP JSON-RPC endpoint:

- `POST /api/v1/mcp/`

Transport capabilities:

- `initialize`
- `tools/list`
- `tools/call`
- `resources/list`
- `resources/read`
- `prompts/list`
- `prompts/get`

Environment:

- `MCP_PORT` (default `4010`)
- `MCP_API_KEY` (optional; when set, requests must include `x-api-key`)

Resources:

- `api2://overview`
- `api2://tables`
- `api2://promotion-logs`

Tools:

- `describe_promotion_surface`
- `list_tables_for_env_version`
- `export_table_data`
- `promote_env`
- `rollback_table`
- `env_status`

## Intended Migration Flow

1. Determine table set for source `{env, version}`.
2. Optionally sync destination schema from source (`schema_sync: true`).
3. Export each source table on source node/instance.
4. Snapshot target table before write.
5. Import/upsert into destination `{env, version}` table.
6. If needed, rollback from latest snapshot.

## Rollback To Specific Snapshot

Examples:

```elixir
# Most recent snapshot (same as rollback/3)
Api2Promotion.rollback_to("users", "prod", "v1", :latest)

# Exact promotion log row id
Api2Promotion.rollback_to("users", "prod", "v1", {:log_id, 42})

# Snapshot at-or-before a specific time
Api2Promotion.rollback_to("users", "prod", "v1", {:at, "2026-02-25T14:00:00Z"})
```

## Track Dev Changes And See Which Env Is Ahead

```elixir
# Record a dev-side write/change
Api2Promotion.track_change("users", "dev", "v1",
  change_type: "upsert",
  source: "admin_ui",
  details: %{user_id: 123}
)

# Compare dev vs prod for v1
Api2Promotion.env_status("dev", "prod", "v1")
```

Note:
- Successful promotions automatically record a `promotion_sync` change event on the destination env.
- For non-promotion writes (for example direct dev edits), call `track_change/4` from your write path.

## Full DB Sync Examples

```elixir
# Preview commands only
Api2Promotion.sync_database(
  source_db_url: "postgres://postgres:postgres@postgres_source:5432/api2_source",
  dest_db_url: "postgres://postgres:postgres@postgres_dest:5432/api2_dest",
  dry_run: true
)

# Full schema+data sync
Api2Promotion.sync_database(
  source_db_url: "postgres://postgres:postgres@postgres_source:5432/api2_source",
  dest_db_url: "postgres://postgres:postgres@postgres_dest:5432/api2_dest"
)
```

## Create A New Version

```elixir
# Create dev v1 from dev v0 for all tables listed in table_meta
Api2Promotion.create_version("dev", "v0", "v1")

# Create only selected tables, replacing any existing target tables
Api2Promotion.create_version("dev", "v0", "v1",
  tables: ["users", "orders"],
  if_exists: :replace
)
```

## Design Goals for API2 Umbrella

1. Safe migrations between instances with strong rollback guarantees.
2. Transport flexibility: `:rpc` and API2 endpoint based promotion.
3. Deterministic behavior by explicit version/environment scoping.
4. Auditability through promotion logs and predictable operation traces.
5. Testable workflows (promotion success, partial failures, rollback correctness).

## Post-Promotion Rebuild And Cache Hooks

`Api2Promotion.Coordinator.promote_env/5` now runs dependency-aware post-promotion hooks based on successfully promoted logical tables.

Trigger rules:

- `tables` -> `rebuild_tables`, `refresh_tables_cache`, `recompile_table_view_schemas`
- `views` -> `rebuild_views`, `refresh_views_cache`, `recompile_table_view_schemas`
- `endpoints` -> `rebuild_endpoints`, `refresh_endpoints_cache`
- `channels` -> `rebuild_channels`, `refresh_channels_cache`

Configure callbacks in runtime config:

```elixir
config :api2_promotion, :post_promotion_actions,
  rebuild_tables: [{MyRuntime, :rebuild_tables, []}],
  refresh_tables_cache: [{MyRuntime, :refresh_tables_cache, []}],
  recompile_table_view_schemas: [{MyRuntime, :recompile_table_view_schemas, []}],
  rebuild_views: [{MyRuntime, :rebuild_views, []}],
  refresh_views_cache: [{MyRuntime, :refresh_views_cache, []}],
  rebuild_endpoints: [{MyRuntime, :rebuild_endpoints, []}],
  refresh_endpoints_cache: [{MyRuntime, :refresh_endpoints_cache, []}],
  rebuild_channels: [{MyRuntime, :rebuild_channels, []}],
  refresh_channels_cache: [{MyRuntime, :refresh_channels_cache, []}]
```

Each callback gets one context map argument:

- `promoted_tables`
- `from_env`
- `to_env`
- `version`
- `promote_opts`

Promotion summary now includes `post_promotion` details.
