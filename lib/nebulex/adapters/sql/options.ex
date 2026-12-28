defmodule Nebulex.Adapters.SQL.Options do
  @moduledoc false

  alias Nebulex.Adapters.SQL.{Codec, Compressor}

  start_opts = [
    repo: [
      type: :atom,
      required: true,
      doc: """
      The `Ecto.Repo` module backing the cache.
      """
    ],
    table: [
      type: :string,
      required: false,
      default: "nebulex_cache",
      doc: """
      The database table name storing cache entries. Defaults to `"nebulex_cache"`.
      """
    ],
    prefix: [
      type: {:or, [:string, nil]},
      required: false,
      default: nil,
      doc: """
      Optional Ecto query prefix (for example, a PostgreSQL schema name).
      """
    ],
    dialect: [
      type: {:or, [:atom, nil]},
      required: false,
      default: nil,
      doc: """
      Optional dialect module implementing `Nebulex.Adapters.SQL.Dialect`.
      Auto-detected from `repo.__adapter__/0` when `nil`.
      """
    ],
    codec: [
      type: {:custom, Codec, :validate_option, []},
      type_doc: "`t:Nebulex.Adapters.SQL.Codec.option/0`",
      required: false,
      default: Codec.Default,
      doc: """
      Codec module or `{module, opts}` tuple implementing
      `Nebulex.Adapters.SQL.Codec` for serializing keys and values. Defaults to
      `Nebulex.Adapters.SQL.Codec.Default`. For the default codec, supports
      `decode_opts:` (for example, `{Nebulex.Adapters.SQL.Codec.Default, decode_opts: [:safe]}`).
      """
    ],
    compression: [
      type: {:custom, Compressor, :validate_option, []},
      type_doc: "`t:Nebulex.Adapters.SQL.Compressor.option/0`",
      required: false,
      default: false,
      doc: """
      Value compression configuration (see `Nebulex.Adapters.SQL.Compressor`).
      Defaults to `false` (disabled). Accepts `false`/`nil`, `true` (auto-selects
      `:zstd` on Erlang/OTP 28+, else `:zlib`), `:zstd`, `:zlib`, a custom
      compressor module, or `{compressor, opts}` (supporting `:min_size`,
      `:level`, and compressor-specific options). Can also be overridden per
      write via `put/3` and `put_all/3`.
      """
    ],
    default_ttl: [
      type: :timeout,
      required: false,
      default: :infinity,
      doc: """
      Default TTL in milliseconds applied to writes when no `:ttl` option is
      given. Defaults to `:infinity` (no expiration).
      """
    ],
    ttl_jitter: [
      type: {:custom, __MODULE__, :validate_jitter, []},
      type_doc: "`t:float/0` in `0.0..1.0` | `nil`",
      required: false,
      default: nil,
      doc: """
      Optional default jitter ratio in `(0.0, 1.0]` added randomly to finite
      TTLs (`ttl + uniform(0..round(ttl * jitter))`) to prevent thundering-herd
      expirations. Can also be overridden per command via `ttl_jitter:`.
      """
    ],
    lazy_delete: [
      type: :boolean,
      required: false,
      default: true,
      doc: """
      Whether `fetch/2` and `ttl/2` lazily delete an expired row when
      encountered. Set to `false` if reading from a read-only replica or if
      strictly deferring deletes to GC/cron.
      """
    ],
    gc_interval: [
      type: {:or, [:pos_integer, nil]},
      required: false,
      default: nil,
      doc: """
      Interval in milliseconds for automatic background garbage collection of
      expired rows (and `:max_size` enforcement). Defaults to `nil` (disabled),
      allowing shared databases like PostgreSQL to sweep via a single scheduled
      job (e.g., Oban cron calling `MyCache.delete_all(query: :expired)`).
      """
    ],
    max_size: [
      type: {:or, [:pos_integer, nil]},
      required: false,
      default: nil,
      doc: """
      Optional maximum entry count enforced during GC sweeps by evicting the
      oldest entries by `touched_at`. Defaults to `nil` (unbounded).
      """
    ],
    batch_size: [
      type: {:or, [:pos_integer, nil]},
      required: false,
      default: nil,
      doc: """
      Maximum number of rows inserted per SQL statement in `put_all/2`.
      Defaults to the dialect's default (`5_000` for Postgres, `500` for SQLite).
      """
    ],
    busy_retries: [
      type: {:or, [:non_neg_integer, nil]},
      required: false,
      default: nil,
      doc: """
      Number of retries on transient lock/busy errors (such as SQLite's
      `SQLITE_BUSY`). Defaults to `20` on SQLite and `0` on Postgres/Generic.
      """
    ],
    busy_backoff_ms: [
      type: :pos_integer,
      required: false,
      default: 25,
      doc: """
      Maximum jittered sleep in milliseconds between busy retries. Defaults to `25`.
      """
    ],
    on_busy: [
      type: {:in, [:error, :drop]},
      required: false,
      default: :error,
      doc: """
      Behavior when all `:busy_retries` are exhausted on a write:
      * `:error` (default) - returns `{:error, %Nebulex.Error{}}`.
      * `:drop` - logs a warning and degrades gracefully (`{:ok, false}` on
        `put`/`put_all`/`expire`/`touch`, `:ok` on `delete`, `{:ok, 0}` on
        `delete_all`) so cache lock contention never crashes callers. Reads,
        `take`, and counter updates (`incr`/`decr`) still return
        `{:error, %Nebulex.Error{}}`.
      """
    ],
    repo_opts: [
      type: :keyword_list,
      required: false,
      default: [],
      doc: """
      Default options forwarded to all `Ecto.Repo` calls (for example,
      `[log: false]`). Per-command `:repo_opts` and `:timeout` override these.
      """
    ],
    stats: [
      type: :boolean,
      required: false,
      default: true,
      doc: """
      Whether to collect cache stats via `Nebulex.Adapters.Common.Info.Stats`.
      Defaults to `true`.
      """
    ]
  ]

  @start_opts_schema NimbleOptions.new!(start_opts)
  @start_opt_keys Keyword.keys(start_opts)

  @spec start_options_docs() :: binary()
  def start_options_docs do
    NimbleOptions.docs(@start_opts_schema)
  end

  @spec validate_start_opts!(keyword()) :: keyword()
  def validate_start_opts!(opts) do
    opts
    |> Keyword.take(@start_opt_keys)
    |> NimbleOptions.validate!(@start_opts_schema)
  end

  @doc false
  def validate_jitter(nil), do: {:ok, nil}

  def validate_jitter(val) when is_number(val) and val >= 0 and val <= 1 do
    {:ok, val / 1}
  end

  def validate_jitter(val) do
    {:error, "expected nil or a number in 0.0..1.0, got: #{inspect(val)}"}
  end
end
