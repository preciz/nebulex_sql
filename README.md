# NebulexSQL

[![CI](https://github.com/preciz/nebulex_sql/actions/workflows/ci.yml/badge.svg)](https://github.com/preciz/nebulex_sql/actions/workflows/ci.yml)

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
- **TTL & Jitter**: Millisecond TTLs and optional `:ttl_jitter` (cache-wide or
  per-command) to prevent thundering-herd expirations.
- **Rich Querying & Streaming**:
  - Standard Nebulex queries: `in: keys` and `query: nil`.
  - `query: :expired` for external/cron sweeps (e.g., Oban).
  - Index-accelerated `query: {:prefix, "user/"}` byte-range scans (no `LIKE`
    wildcard pitfalls or collation issues).
  - Full `%Ecto.Query{}` composability via `Nebulex.Adapters.SQL.Query`.
  - Keyset-paginated lazy `stream/2` that works outside DB transactions.
- **Fast, pluggable serialization & compression**:
  - `Nebulex.Adapters.SQL.Codec.Default` passes raw binaries through without
    ETF wrapping, encodes map/struct keys deterministically, and supports
    `:decode_opts` (e.g., `[:safe]`) or custom `:decode_fun` (e.g.,
    `&Plug.Crypto.non_executable_binary_to_term/1`).
  - Orthogonal `Nebulex.Adapters.SQL.Compressor` layer with built-in **Zstd**
    (Erlang/OTP 28+ `:zstd`) and **Zlib** (`:zlib`), `compression: true`
    auto-selection, configurable `:min_size` threshold and `:level`, automatic
    fallback for incompressible payloads, per-write overrides, and
    self-describing wire tags for zero-downtime algorithm switching.
- **Flexible Garbage Collection**: Opt into per-node background GC via
  `:gc_interval` (ideal for local SQLite) or leave it `nil` and sweep from a
  single cron/Oban worker (ideal for shared PostgreSQL), with optional
  `:max_size` eviction by `touched_at`.

## Installation

Add `:nebulex_sql` (and `:decorator` if using `Nebulex.Caching`) to `mix.exs`:

```elixir
def deps do
  [
    {:nebulex_sql, "~> 0.3.1"},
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
  compression: :zstd,
  repo_opts: [log: false]
```

Compression also supports `compression: true` (auto-selects `:zstd` on OTP 28+,
else `:zlib`), `{:zstd, level: 3, min_size: 256}`, `:zlib`, custom
`Nebulex.Adapters.SQL.Compressor` modules, and per-write overrides like
`MyApp.Cache.put("avatar.jpg", bytes, compression: false)`.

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

### Declarative Caching (`Nebulex.Caching`)

Use `&Nebulex.Adapters.SQL.generate_key/1` as `:default_key_generator` so
decorated functions get deterministic SHA-256 binary keys scoped by module,
function, and arity — avoiding cross-function collisions, 32-bit `phash2`
collisions, and PostgreSQL's ~2,704-byte B-tree primary key limit on large
arguments:

```elixir
defmodule MyApp.Search do
  use Nebulex.Caching,
    cache: MyApp.Cache,
    default_key_generator: &Nebulex.Adapters.SQL.generate_key/1

  @decorate cacheable(opts: [ttl: :timer.hours(24)])
  def query(model, long_prompt) do
    ...
  end
end

# Evict all cached entries for a function or module via prefix scan
MyApp.Cache.delete_all(query: {:prefix, "#{inspect(MyApp.Search)}/query/"})
```

> **Note:** Per `Nebulex.Caching.Decorators.Context`, `context.args` only
> includes arguments bound to non-underscored variables — literal clause heads
> (e.g. `def fetch(:provider_a, id)`) and destructured structs without a
> variable binding (e.g. `%User{id: id}`) are excluded. Bind a variable
> (`provider` or `%User{} = user`) or pass an explicit `:key` when needed.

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
