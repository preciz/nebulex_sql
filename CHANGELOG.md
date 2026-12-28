# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.3.1] - 2026-12-28

### Added

- Added `:decode_fun` option to `Nebulex.Adapters.SQL.Codec.Default` (accepting
  a 1-arity function or `{module, function}` tuple, e.g.,
  `&Plug.Crypto.non_executable_binary_to_term/1`) for custom ETF term decoding.
- Added `Nebulex.Adapters.SQL.generate_key/1`, a deterministic SHA-256 binary
  key generator for `Nebulex.Caching` (`default_key_generator:`) scoped by
  module, function name, and arity, compatible with `{:prefix, ...}` eviction
  and safe for PostgreSQL's B-tree key size limit.

## [0.3.0] - 2026-12-28

### Changed

- Migrated from deprecated `c:Ecto.Repo.transaction/2` to `c:Ecto.Repo.transact/2`
  (requires Ecto `~> 3.13`).

### Fixed

- `stream/2` now preserves an existing `:offset` (literal or pinned) on custom
  `%Ecto.Query{}` queries without a `:limit`, instead of resetting offset to `0`.
- Passing a custom `%Ecto.Query{}` with a `:select` clause to `get_all/2` or
  `stream/2` now raises a clear `Nebulex.QueryError` instead of
  `Ecto.Query.CompileError`.

## [0.2.0] - 2026-12-28

### Changed

- Removed `:default_ttl` option to match Nebulex 3's `:ttl` semantics (where
  omitted `:ttl` and explicit `ttl: :infinity` are indistinguishable at the
  adapter boundary).

### Fixed

- `on_busy: :drop` now returns `{:ok, 0}` for `delete_all/2` (instead of bare
  `:ok`) and `{:error, %Nebulex.Error{}}` for `incr`/`decr` (`update_counter/6`,
  instead of `{:ok, false}`), matching Nebulex 3.1 adapter return contracts.

## [0.1.0] - 2026-12-28

### Added

- Initial release of `Nebulex.Adapters.SQL` for Nebulex 3.1+.
- Full implementation of `Nebulex.Adapter`, `Nebulex.Adapter.KV`,
  `Nebulex.Adapter.CompositeKV`, `Nebulex.Adapter.Queryable`,
  `Nebulex.Adapter.Transaction`, `Nebulex.Adapter.Observable`, and
  `Nebulex.Adapter.Info` (including `:storage` info and built-in stats).
- First-class `PostgreSQL` (`UNLOGGED` tables, `fillfactor`, partial `expires_at`
  index, single-roundtrip upserts, `RETURNING`, `FOR UPDATE`) and `SQLite`
  (`BEGIN IMMEDIATE` write transactions, `SQLITE_BUSY` retry with optional
  graceful write-drop) dialects, plus a portable `Generic` dialect for other
  Ecto SQL adapters (MySQL/MyXQL, TDS, CockroachDB, etc.).
- Pluggable `Nebulex.Adapters.SQL.Codec` behaviour and default binary-aware,
  deterministic codec with `:decode_opts` (`codec: {Codec.Default, decode_opts: [:safe]}`).
- Orthogonal `Nebulex.Adapters.SQL.Compressor` behaviour with built-in Zstandard
  (`:zstd` on Erlang/OTP 28+) and Zlib (`:zlib`), `compression: true`
  auto-selection, `:min_size` threshold, incompressible fallback, per-write
  overrides, and self-describing wire envelopes.
- Composable Ecto querying via `Nebulex.Adapters.SQL.Query`, index-accelerated
  `{:prefix, binary}` queries, `:expired` queries, and keyset-paginated lazy
  streaming (`stream/2`).
- Built-in `:default_ttl`, `:ttl_jitter`, lazy expiration on read, and optional
  background or external garbage collection (`Nebulex.Adapters.SQL.GC`) with
  optional `:max_size` LRU-by-`touched_at` eviction.
- Versioned migration helper `Nebulex.Adapters.SQL.Migration`.

[0.3.1]: https://github.com/preciz/nebulex_sql/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/preciz/nebulex_sql/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/preciz/nebulex_sql/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/preciz/nebulex_sql/releases/tag/v0.1.0
