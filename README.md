# NebulexSQL

A fast, general-purpose **SQL** cache adapter for **Nebulex 3** (backed by Ecto),
supporting **PostgreSQL**, **SQLite (`ecto_sqlite3`)**, and any other Ecto SQL
adapter.

Use your existing PostgreSQL database as a shared, persistent cache across BEAM
nodes (without introducing Redis), or use SQLite as a durable node-local cache —
all behind the standard `Nebulex.Cache` and `Nebulex.Caching` APIs, with full
`Ecto.Adapters.SQL.Sandbox` support for `async: true` tests.

## Features

- **Full Nebulex 3.1 adapter**: Implements `KV`, `CompositeKV`, `Queryable`,
  `Transaction`, `Observable`, and `Info` (with stats and `:storage` metadata).
- **First-class PostgreSQL & SQLite support, open to any Ecto SQL adapter**:
  - **PostgreSQL**: `UNLOGGED` tables, `fillfactor = 90`, partial `expires_at`
    index, single-roundtrip atomic upserts (`put`, `put_new`, `keep_ttl`),
    `DELETE ... RETURNING` for `take/2`, `FOR UPDATE` counters, and schema
    `:prefix` isolation.
  - **SQLite**: Partial `expires_at` index, single-roundtrip upserts,
    `BEGIN IMMEDIATE` write transactions, configurable `SQLITE_BUSY` retry with
    jittered backoff, and optional `on_busy: :drop` graceful degradation.
  - **Other Ecto adapters**: Portable `Generic` dialect (handles MyXQL, TDS,
    CockroachDB, etc.) and an extensible `Nebulex.Adapters.SQL.Dialect`
    behaviour.
- **TTL & Jitter**: Millisecond TTLs, optional `:default_ttl`, and `:ttl_jitter`
  (cache-wide or per-command) to prevent thundering-herd expirations.
- **Rich Querying & Streaming**:
  - Standard Nebulex queries: `in: keys` and `query: nil`.
  - `query: :expired` for external/cron sweeps (e.g., Oban).
  - Index-accelerated `query: {:prefix, "user/"}` byte-range scans (no `LIKE`
    wildcard pitfalls or collation issues).
  - Full `%Ecto.Query{}` composability via `Nebulex.Adapters.SQL.Query`.
  - Keyset-paginated lazy `stream/2` that works outside DB transactions.
- **Fast, pluggable serialization**: `Nebulex.Adapters.SQL.Codec.Default`
  passes raw binaries through without ETF wrapping or double-compression,
  encodes terms deterministically for canonical map keys, and supports optional
  zlib compression and `:decode_opts` (e.g., `[:safe]`).
- **Flexible Garbage Collection**: Opt into per-node background GC via
  `:gc_interval` (ideal for local SQLite) or leave it `nil` and sweep from a
  single cron/Oban worker (ideal for shared PostgreSQL), with optional
  `:max_size` eviction by `touched_at`.

## Installation

Add `:nebulex_sql` (and `:decorator` if using `Nebulex.Caching`) to `mix.exs`:

```elixir
def deps do
  [
    {:nebulex_sql, "~> 0.1.0"},
    {:decorator, "~> 1.4"}
  ]
end
```

## Quick Start

### 1. Create the cache table migration

```elixir
defmodule MyApp.Repo.Migrations.CreateNebulexCache do
  use Ecto.Migration

  def up, do: Nebulex.Adapters.SQL.Migration.up()
  def down, do: Nebulex.Adapters.SQL.Migration.down()
end
```

On PostgreSQL this creates an `UNLOGGED` table with `fillfactor = 90` and a
partial index on `expires_at WHERE expires_at IS NOT NULL`. Pass
`unlogged: false`, `table: "my_cache"`, `prefix: "cache"`, or
`touched_at_index: true` to customize.

### 2. Define your cache

```elixir
defmodule MyApp.Cache do
  use Nebulex.Cache,
    otp_app: :my_app,
    adapter: Nebulex.Adapters.SQL
end
```

### 3. Configure it

**Shared PostgreSQL cache** (swept by Oban cron or external scheduler):

```elixir
config :my_app, MyApp.Cache,
  repo: MyApp.Repo,
  table: "nebulex_cache",
  ttl_jitter: 0.2,
  codec_opts: [compress: true],
  repo_opts: [log: false]
```

**Node-local SQLite cache** (with background GC and busy-drop protection):

```elixir
config :my_app, MyApp.LocalDiskCache,
  repo: MyApp.LiteRepo,
  table: "nebulex_cache",
  gc_interval: :timer.hours(6),
  on_busy: :drop,
  repo_opts: [log: false]
```

### 4. Add it to your supervision tree

Start the cache **after** its `Ecto.Repo`:

```elixir
children = [
  MyApp.Repo,
  MyApp.Cache
]
```

### 5. Use it with `Nebulex.Cache` or `Nebulex.Caching`

```elixir
MyApp.Cache.put("user/123", %{name: "Ada"}, ttl: :timer.hours(1))
{:ok, %{name: "Ada"}} = MyApp.Cache.fetch("user/123")

# Prefix eviction (uses the primary key B-tree index)
{:ok, _deleted} = MyApp.Cache.delete_all(query: {:prefix, "user/"})

# Sweep expired entries (e.g., from an Oban cron worker)
{:ok, _expired} = MyApp.Cache.delete_all(query: :expired)
```

### Composable Ecto Queries

```elixir
import Ecto.Query
alias Nebulex.Adapters.SQL.Query, as: CacheQuery

query =
  MyApp.Cache
  |> CacheQuery.base()
  |> CacheQuery.alive()
  |> CacheQuery.prefix("history/")
  |> order_by([c], desc: c.key)
  |> limit(20)

{:ok, recent_values} = MyApp.Cache.get_all(query: query, select: :value)
```

## License

MIT — see [LICENSE](LICENSE).
