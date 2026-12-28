defmodule Nebulex.Adapters.SQL do
  @moduledoc """
  A fast, general-purpose SQL cache adapter for Nebulex 3 (backed by Ecto).

  Supports **PostgreSQL**, **SQLite (`ecto_sqlite3`)**, and any other Ecto SQL
  adapter via an extensible dialect system (`Nebulex.Adapters.SQL.Dialect`),
  pluggable key/value serialization (`Nebulex.Adapters.SQL.Codec`),
  orthogonal value compression (`Nebulex.Adapters.SQL.Compressor`), and
  composable Ecto queries (`Nebulex.Adapters.SQL.Query`).

  ## Features

    * **Multi-database**: First-class PostgreSQL (single-roundtrip upserts,
      `RETURNING`, `FOR UPDATE`, `UNLOGGED` tables, partial indexes) and SQLite
      (single-roundtrip upserts, `RETURNING`, `BEGIN IMMEDIATE` write
      transactions, `SQLITE_BUSY` retry & optional graceful write-drop), plus a
      portable `Generic` dialect for other Ecto SQL adapters (MySQL/MyXQL, TDS,
      etc.).
    * **Full Nebulex 3.1 compliance**: Implements `Nebulex.Adapter`,
      `Nebulex.Adapter.KV`, `Nebulex.Adapter.CompositeKV`,
      `Nebulex.Adapter.Queryable`, `Nebulex.Adapter.Transaction`,
      `Nebulex.Adapter.Observable`, and `Nebulex.Adapter.Info` (with stats).
    * **TTL & Jitter**: Millisecond-precision TTLs, optional `:ttl_jitter` to
      prevent thundering herds, lazy expiration on read, and optional background
      or external GC sweeps.
    * **Rich Querying**: Supports `{:in, keys}`, `nil` (all alive), `:expired`,
      index-accelerated `{:prefix, binary}`, and arbitrary `%Ecto.Query{}`
      values via `Nebulex.Adapters.SQL.Query`, plus keyset-paginated lazy
      streaming (`stream/2`).
    * **Ecto SQL Sandbox friendly**: Automatically participates in Ecto test
      sandboxes for fast, `async: true` isolated tests.

  ## Configuration Options

  #{Nebulex.Adapters.SQL.Options.start_options_docs()}

  ## Usage

  1. Create a migration using `Nebulex.Adapters.SQL.Migration`:

      ```elixir
      defmodule MyApp.Repo.Migrations.CreateNebulexCache do
        use Ecto.Migration

        def up, do: Nebulex.Adapters.SQL.Migration.up()
        def down, do: Nebulex.Adapters.SQL.Migration.down()
      end
      ```

  2. Define your cache module:

      ```elixir
      defmodule MyApp.Cache do
        use Nebulex.Cache,
          otp_app: :my_app,
          adapter: Nebulex.Adapters.SQL
      end
      ```

  3. Configure the cache in `config/config.exs`:

      ```elixir
      config :my_app, MyApp.Cache,
        repo: MyApp.Repo,
        table: "nebulex_cache",
        ttl_jitter: 0.2,
        repo_opts: [log: false]
      ```

  4. Add `MyApp.Cache` to your application supervision tree (after `MyApp.Repo`).

  ## Declarative Caching (`Nebulex.Caching`)

  When using `Nebulex.Caching` decorators with a shared SQL cache, configure
  `default_key_generator: &Nebulex.Adapters.SQL.generate_key/1` to avoid
  cross-function collisions, PostgreSQL's ~2,704-byte B-tree key limit on large
  arguments, and 32-bit `:erlang.phash2/1` hash collisions. See `generate_key/1`
  for details and `Context.args` caveats.

  ## Queryable API

  In addition to Nebulex's shared queries (`in: keys` and `query: nil`), this
  adapter supports:

    * `query: :expired` - Matches expired entries (`MyCache.delete_all(query: :expired)`).
    * `query: {:prefix, "user/"}` - Matches alive binary keys with the given prefix
      using a B-tree index range scan. (When used with `delete_all`, deletes all
      rows matching the prefix including expired rows.)
    * `query: %Ecto.Query{}` - Runs a custom Ecto query (see
      `Nebulex.Adapters.SQL.Query`).
  """

  @behaviour Nebulex.Adapter
  @behaviour Nebulex.Adapter.KV
  @behaviour Nebulex.Adapter.Queryable
  @behaviour Nebulex.Adapter.Transaction

  use Nebulex.Adapter.CompositeKV
  use Nebulex.Adapter.Observable
  use Nebulex.Adapters.Common.Info

  import Ecto.Query
  import Nebulex.Utils, only: [wrap_error: 2]

  require Logger

  alias Nebulex.Adapters.Common.Info
  alias Nebulex.Adapters.Common.Info.Stats
  alias Nebulex.Adapters.SQL.{Compressor, Dialect, Entry, GC, Options, Query}
  alias Nebulex.Time

  @compile {:inline,
            now: 0,
            expires_at: 2,
            build_repo_opts: 2,
            build_upsert_opts: 2,
            build_write_tx_opts: 2,
            alive_entry?: 2,
            encode_value: 3,
            decode_value: 2,
            resolve_runtime_compression: 2,
            project_row: 3}

  ## Key Generator for Nebulex.Caching

  @doc """
  SQL-safe key generator for `Nebulex.Caching` decorators.

  Pass `&Nebulex.Adapters.SQL.generate_key/1` as `:default_key_generator` when
  using `Nebulex.Caching`:

      defmodule MyApp.Search do
        use Nebulex.Caching,
          cache: MyApp.Cache,
          default_key_generator: &Nebulex.Adapters.SQL.generate_key/1

        @decorate cacheable(opts: [ttl: :timer.hours(24)])
        def web_search(model, long_prompt) do
          ...
        end
      end

  Generates a deterministic, fixed-size binary key of the form:

      "\#{inspect(module)}/\#{function_name}/\#{arity}/\#{sha256_hex}"

  Compared to Nebulex's default key generator, this avoids:

    * Cross-module, cross-function, and cross-arity collisions on a shared SQL table.
    * PostgreSQL's B-tree primary key size limit (~2,704 bytes) when arguments are large.
    * 32-bit `:erlang.phash2/1` birthday collisions on long-lived caches.

  Because the key is a binary prefixed with module, function name, and arity,
  you can evict cached results with index-accelerated prefix queries:

      MyApp.Cache.delete_all(query: {:prefix, "\#{inspect(MyApp.Search)}/web_search/"})

  ## Caveat on `Context.args`

  Per `Nebulex.Caching.Decorators.Context`, `context.args` only includes
  arguments bound to non-underscored variables. Underscored arguments (`_opts`),
  literal pattern matches (`def fetch(:provider_a, id)`), and destructured
  structs without a variable binding (`%User{id: id}`) are excluded from
  `context.args`. Bind a variable (for example, `provider` or `%User{} = user`)
  or pass an explicit `:key` option when those clauses must produce distinct keys.
  """
  @spec generate_key(%{
          required(:module) => module(),
          required(:function_name) => atom(),
          required(:arity) => non_neg_integer(),
          required(:args) => list()
        }) :: binary()
  def generate_key(%{module: module, function_name: fun, arity: arity, args: args}) do
    hash =
      args
      |> :erlang.term_to_binary([:deterministic])
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)

    "#{inspect(module)}/#{fun}/#{arity}/#{hash}"
  end

  ## Nebulex.Adapter

  @impl true
  defmacro __before_compile__(_env), do: :ok

  @impl true
  def init(opts) do
    telemetry_prefix = Keyword.fetch!(opts, :telemetry_prefix)
    validated = Options.validate_start_opts!(opts)

    repo = Keyword.fetch!(validated, :repo)
    table = Keyword.fetch!(validated, :table)
    prefix = Keyword.fetch!(validated, :prefix)
    ecto_adapter = repo.__adapter__()
    dialect = Keyword.fetch!(validated, :dialect) || Dialect.detect(repo)
    %{module: codec, state: codec_state} = Keyword.fetch!(validated, :codec)
    compression = Keyword.fetch!(validated, :compression)
    ttl_jitter = Keyword.fetch!(validated, :ttl_jitter)
    lazy_delete = Keyword.fetch!(validated, :lazy_delete)
    gc_interval = Keyword.fetch!(validated, :gc_interval)
    max_size = Keyword.fetch!(validated, :max_size)
    batch_size = Keyword.fetch!(validated, :batch_size) || dialect.default_batch_size()
    busy_retries = Keyword.fetch!(validated, :busy_retries) || dialect.default_busy_retries()
    busy_backoff_ms = Keyword.fetch!(validated, :busy_backoff_ms)
    on_busy = Keyword.fetch!(validated, :on_busy)
    stats? = Keyword.fetch!(validated, :stats)

    base_repo_opts =
      validated
      |> Keyword.fetch!(:repo_opts)
      |> maybe_put_prefix(prefix)

    conflict_target_opt =
      case dialect.conflict_target(ecto_adapter) do
        nil -> []
        target -> [conflict_target: target]
      end

    upsert_opts =
      [on_conflict: {:replace, [:value, :expires_at, :touched_at]}] ++
        conflict_target_opt ++ base_repo_opts

    insert_nothing_opts = [on_conflict: :nothing] ++ conflict_target_opt ++ base_repo_opts
    write_tx_opts = dialect.write_transaction_opts() ++ base_repo_opts

    stats_counter = if stats?, do: Stats.init(telemetry_prefix), else: nil

    meta = %{
      repo: repo,
      table: table,
      prefix: prefix,
      dialect: dialect,
      codec: codec,
      codec_state: codec_state,
      compression: compression,
      ttl_jitter: ttl_jitter,
      lazy_delete: lazy_delete,
      gc_interval: gc_interval,
      max_size: max_size,
      batch_size: batch_size,
      busy_retries: busy_retries,
      busy_backoff_ms: busy_backoff_ms,
      on_busy: on_busy,
      repo_opts: base_repo_opts,
      conflict_target_opt: conflict_target_opt,
      upsert_opts: upsert_opts,
      insert_nothing_opts: insert_nothing_opts,
      write_tx_opts: write_tx_opts,
      stats_counter: stats_counter
    }

    child_spec = Supervisor.child_spec({GC, meta}, id: GC)
    {:ok, child_spec, meta}
  end

  ## Nebulex.Adapter.Info

  @impl true
  def info(adapter_meta, :all, _opts) do
    info =
      adapter_meta
      |> Info.info(:all)
      |> Map.put(:storage, storage_info(adapter_meta))

    {:ok, info}
  end

  def info(adapter_meta, :storage, _opts) do
    {:ok, storage_info(adapter_meta)}
  end

  def info(adapter_meta, spec, _opts) when is_list(spec) do
    result =
      for item <- spec, into: %{} do
        case item do
          :storage -> {:storage, storage_info(adapter_meta)}
          other -> {other, Info.info(adapter_meta, other)}
        end
      end

    {:ok, result}
  end

  def info(adapter_meta, spec, _opts) do
    {:ok, Info.info(adapter_meta, spec)}
  end

  defp storage_info(meta) do
    %{
      repo: meta.repo,
      table: meta.table,
      prefix: meta.prefix,
      dialect: meta.dialect,
      codec: meta.codec,
      compression: meta.compression && meta.compression.module
    }
  end

  ## Nebulex.Adapter.KV

  @impl true
  def fetch(
        %{repo: repo, table: table, codec: codec, codec_state: codec_state} = meta,
        key,
        opts
      ) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)
    now = now()

    with_retry(meta, :read, fn ->
      query =
        from(c in table,
          where: c.key == ^encoded_key,
          select: {c.value, c.expires_at}
        )

      case repo.all(query, repo_opts) do
        [] ->
          wrap_error(Nebulex.KeyError, key: key, reason: :not_found)

        [{value, expires_at}] when is_nil(expires_at) or expires_at > now ->
          {:ok, decode_value(meta, value)}

        [{_value, _expires_at}] ->
          maybe_lazy_delete(meta, encoded_key, now, repo_opts)
          wrap_error(Nebulex.KeyError, key: key, reason: :expired)
      end
    end)
  end

  @impl true
  def put(
        %{codec: codec, codec_state: codec_state} = meta,
        key,
        value,
        on_write,
        ttl,
        keep_ttl?,
        opts
      ) do
    now = now()
    effective_ttl = resolve_ttl(meta, ttl, opts)
    exp = expires_at(now, effective_ttl)
    encoded_key = codec.encode_key(key, codec_state)
    encoded_value = encode_value(meta, value, opts)

    with_retry(meta, :write, fn ->
      do_put(on_write, meta, encoded_key, encoded_value, exp, now, keep_ttl?, opts)
    end)
  end

  defp do_put(:put, %{repo: repo, table: table} = meta, key, value, exp, now, false, opts) do
    row = %{key: key, value: value, expires_at: exp, touched_at: now}
    {_count, _} = repo.insert_all(table, [row], build_upsert_opts(meta, opts))
    {:ok, true}
  end

  defp do_put(
         :put,
         %{repo: repo, table: table, dialect: dialect, conflict_target_opt: target_opt} = meta,
         key,
         value,
         exp,
         now,
         true,
         opts
       ) do
    repo_opts = build_repo_opts(meta, opts)
    row = %{key: key, value: value, expires_at: exp, touched_at: now}

    if dialect.supports_conditional_upsert?() do
      conflict_query = Dialect.keep_ttl_conflict_query(table, now)
      insert_opts = [on_conflict: conflict_query] ++ target_opt ++ repo_opts
      {_count, _} = repo.insert_all(table, [row], insert_opts)
      {:ok, true}
    else
      {updated, _} =
        from(c in table,
          where: c.key == ^key and (is_nil(c.expires_at) or c.expires_at > ^now)
        )
        |> repo.update_all([set: [value: value, touched_at: now]], repo_opts)

      if updated > 0 do
        {:ok, true}
      else
        do_put(:put, meta, key, value, exp, now, false, opts)
      end
    end
  end

  defp do_put(
         :put_new,
         %{repo: repo, table: table, dialect: dialect, conflict_target_opt: target_opt} = meta,
         key,
         value,
         exp,
         now,
         _keep_ttl?,
         opts
       ) do
    repo_opts = build_repo_opts(meta, opts)
    row = %{key: key, value: value, expires_at: exp, touched_at: now}

    if dialect.supports_conditional_upsert?() do
      conflict_query = Dialect.put_new_conflict_query(table, now)
      insert_opts = [on_conflict: conflict_query] ++ target_opt ++ repo_opts
      {count, _} = repo.insert_all(table, [row], insert_opts)
      {:ok, count > 0}
    else
      tx_opts = build_write_tx_opts(meta, opts)
      insert_opts = [on_conflict: :nothing] ++ target_opt ++ repo_opts

      repo.transact(
        fn ->
          from(c in table,
            where: c.key == ^key and not is_nil(c.expires_at) and c.expires_at <= ^now
          )
          |> repo.delete_all(repo_opts)

          {count, _} = repo.insert_all(table, [row], insert_opts)
          {:ok, count > 0}
        end,
        tx_opts
      )
    end
  end

  defp do_put(:replace, %{repo: repo, table: table} = meta, key, value, exp, now, keep_ttl?, opts) do
    repo_opts = build_repo_opts(meta, opts)

    updates =
      if keep_ttl? do
        [value: value, touched_at: now]
      else
        [value: value, expires_at: exp, touched_at: now]
      end

    {count, _} =
      from(c in table,
        where: c.key == ^key and (is_nil(c.expires_at) or c.expires_at > ^now)
      )
      |> repo.update_all([set: updates], repo_opts)

    {:ok, count > 0}
  end

  @impl true
  def put_all(
        %{codec: codec, codec_state: codec_state, compression: default_comp} = meta,
        entries,
        on_write,
        ttl,
        opts
      ) do
    now = now()
    effective_ttl = resolve_ttl(meta, ttl, opts)
    exp = expires_at(now, effective_ttl)
    comp = resolve_runtime_compression(default_comp, opts)
    rows = encode_entries(entries, codec, codec_state, comp, exp, now)

    if rows == [] do
      {:ok, true}
    else
      with_retry(meta, :write, fn ->
        do_put_all(on_write, meta, rows, now, opts)
      end)
    end
  end

  # When entries is a map with the default codec, keys are already unique so we
  # skip the intermediate deduplication map allocation.
  defp encode_entries(
         %{} = entries,
         Nebulex.Adapters.SQL.Codec.Default = codec,
         state,
         comp,
         exp,
         now
       ) do
    Enum.map(entries, fn {k, v} ->
      %{
        key: codec.encode_key(k, state),
        value: v |> codec.encode_value(state) |> Compressor.wrap(comp),
        expires_at: exp,
        touched_at: now
      }
    end)
  end

  defp encode_entries([{k, v}], codec, state, comp, exp, now) do
    [
      %{
        key: codec.encode_key(k, state),
        value: v |> codec.encode_value(state) |> Compressor.wrap(comp),
        expires_at: exp,
        touched_at: now
      }
    ]
  end

  defp encode_entries(entries, codec, state, comp, exp, now) do
    entries
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      encoded_key = codec.encode_key(k, state)

      Map.put(acc, encoded_key, %{
        key: encoded_key,
        value: v |> codec.encode_value(state) |> Compressor.wrap(comp),
        expires_at: exp,
        touched_at: now
      })
    end)
    |> Map.values()
  end

  defp do_put_all(
         :put,
         %{repo: repo, table: table, batch_size: batch_size} = meta,
         rows,
         _now,
         opts
       ) do
    insert_opts = build_upsert_opts(meta, opts)

    rows
    |> Enum.chunk_every(batch_size)
    |> Enum.each(fn chunk ->
      {_count, _} = repo.insert_all(table, chunk, insert_opts)
    end)

    {:ok, true}
  end

  defp do_put_all(
         :put_new,
         %{
           repo: repo,
           table: table,
           dialect: dialect,
           batch_size: batch_size,
           conflict_target_opt: target_opt
         } = meta,
         rows,
         now,
         opts
       ) do
    repo_opts = build_repo_opts(meta, opts)
    tx_opts = build_write_tx_opts(meta, opts)
    encoded_keys = Enum.map(rows, & &1.key)

    result =
      repo.transact(
        fn ->
          any_alive? =
            encoded_keys
            |> Enum.chunk_every(batch_size)
            |> Enum.any?(fn key_chunk ->
              from(c in table,
                where: c.key in ^key_chunk and (is_nil(c.expires_at) or c.expires_at > ^now)
              )
              |> repo.exists?(repo_opts)
            end)

          if any_alive? do
            {:ok, false}
          else
            insert_all_new_atomic(
              repo,
              table,
              dialect,
              target_opt,
              rows,
              encoded_keys,
              now,
              batch_size,
              repo_opts
            )
          end
        end,
        tx_opts
      )

    case result do
      {:ok, inserted?} -> {:ok, inserted?}
      {:error, :conflict} -> {:ok, false}
    end
  end

  defp insert_all_new_atomic(
         repo,
         table,
         dialect,
         target_opt,
         rows,
         encoded_keys,
         now,
         batch_size,
         repo_opts
       ) do
    if dialect.supports_conditional_upsert?() do
      conflict_query = Dialect.put_new_conflict_query(table, now)
      insert_opts = [on_conflict: conflict_query] ++ target_opt ++ repo_opts
      insert_chunks_or_conflict(repo, table, rows, batch_size, insert_opts)
    else
      Enum.each(Enum.chunk_every(encoded_keys, batch_size), fn key_chunk ->
        from(c in table,
          where: c.key in ^key_chunk and not is_nil(c.expires_at) and c.expires_at <= ^now
        )
        |> repo.delete_all(repo_opts)
      end)

      insert_opts = [on_conflict: :nothing] ++ target_opt ++ repo_opts
      insert_chunks_or_conflict(repo, table, rows, batch_size, insert_opts)
    end
  end

  defp insert_chunks_or_conflict(repo, table, rows, batch_size, insert_opts) do
    rows
    |> Enum.chunk_every(batch_size)
    |> Enum.reduce_while({:ok, true}, fn chunk, acc ->
      {count, _} = repo.insert_all(table, chunk, insert_opts)
      if count == length(chunk), do: {:cont, acc}, else: {:halt, {:error, :conflict}}
    end)
  end

  @impl true
  def delete(
        %{repo: repo, table: table, codec: codec, codec_state: codec_state} = meta,
        key,
        opts
      ) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)

    with_retry(meta, :delete, fn ->
      from(c in table, where: c.key == ^encoded_key)
      |> repo.delete_all(repo_opts)

      :ok
    end)
  end

  @impl true
  def take(
        %{repo: repo, table: table, codec: codec, codec_state: codec_state, dialect: dialect} =
          meta,
        key,
        opts
      ) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)
    now = now()

    with_retry(meta, :read_write, fn ->
      if dialect.supports_returning?() do
        query =
          from(c in table,
            where: c.key == ^encoded_key,
            select: {c.value, c.expires_at}
          )

        case repo.delete_all(query, repo_opts) do
          {0, _} ->
            wrap_error(Nebulex.KeyError, key: key, reason: :not_found)

          {_, [{value, expires_at}]} when is_nil(expires_at) or expires_at > now ->
            {:ok, decode_value(meta, value)}

          {_, [{_value, _expires_at}]} ->
            wrap_error(Nebulex.KeyError, key: key, reason: :expired)
        end
      else
        tx_opts = build_write_tx_opts(meta, opts)

        {:ok, outcome} =
          repo.transact(
            fn ->
              row =
                from(c in table,
                  where: c.key == ^encoded_key,
                  select: {c.value, c.expires_at}
                )
                |> dialect.lock_for_update()
                |> repo.all(repo_opts)

              outcome =
                case row do
                  [] ->
                    {:error, :not_found}

                  [{value, expires_at}] ->
                    from(c in table, where: c.key == ^encoded_key)
                    |> repo.delete_all(repo_opts)

                    if alive_entry?(expires_at, now) do
                      {:ok, decode_value(meta, value)}
                    else
                      {:error, :expired}
                    end
                end

              {:ok, outcome}
            end,
            tx_opts
          )

        case outcome do
          {:ok, val} -> {:ok, val}
          {:error, reason} -> wrap_error(Nebulex.KeyError, key: key, reason: reason)
        end
      end
    end)
  end

  @impl true
  def update_counter(
        %{repo: repo, codec: codec, codec_state: codec_state} = meta,
        key,
        amount,
        default,
        ttl,
        opts
      ) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)
    tx_opts = build_write_tx_opts(meta, opts)
    now = now()
    effective_ttl = resolve_ttl(meta, ttl, opts)
    exp = expires_at(now, effective_ttl)

    with_retry(meta, :read_write, fn ->
      case repo.transact(
             fn ->
               do_update_counter(meta, encoded_key, amount, default, exp, now, repo_opts, opts)
             end,
             tx_opts
           ) do
        {:ok, new_val} -> {:ok, new_val}
        {:error, reason} -> wrap_error(Nebulex.Error, reason: reason)
      end
    end)
  end

  defp do_update_counter(
         %{repo: repo, table: table, dialect: dialect} = meta,
         encoded_key,
         amount,
         default,
         exp,
         now,
         repo_opts,
         opts
       ) do
    query =
      from(c in table,
        where: c.key == ^encoded_key,
        select: {c.value, c.expires_at}
      )
      |> dialect.lock_for_update()

    case repo.all(query, repo_opts) do
      [] ->
        new_val = default + amount

        row = %{
          key: encoded_key,
          value: encode_value(meta, new_val, opts),
          expires_at: exp,
          touched_at: now
        }

        insert_opts = build_insert_nothing_opts(meta, opts)

        case repo.insert_all(table, [row], insert_opts) do
          {1, _} ->
            {:ok, new_val}

          {0, _} ->
            do_update_counter(meta, encoded_key, amount, default, exp, now, repo_opts, opts)
        end

      [{_value, expires_at}] when not is_nil(expires_at) and expires_at <= now ->
        new_val = default + amount
        encoded_val = encode_value(meta, new_val, opts)

        from(c in table, where: c.key == ^encoded_key)
        |> repo.update_all(
          [set: [value: encoded_val, expires_at: exp, touched_at: now]],
          repo_opts
        )

        {:ok, new_val}

      [{value, _expires_at}] ->
        case decode_value(meta, value) do
          current when is_integer(current) ->
            new_val = current + amount

            if amount != 0 do
              encoded_val = encode_value(meta, new_val, opts)

              from(c in table, where: c.key == ^encoded_key)
              |> repo.update_all([set: [value: encoded_val, touched_at: now]], repo_opts)
            end

            {:ok, new_val}

          other ->
            {:error, {:invalid_counter_value, other}}
        end
    end
  end

  @impl true
  def has_key?(
        %{repo: repo, table: table, codec: codec, codec_state: codec_state} = meta,
        key,
        opts
      ) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)
    now = now()

    with_retry(meta, :read, fn ->
      exists? =
        from(c in table,
          where: c.key == ^encoded_key and (is_nil(c.expires_at) or c.expires_at > ^now)
        )
        |> repo.exists?(repo_opts)

      {:ok, exists?}
    end)
  end

  @impl true
  def ttl(%{repo: repo, table: table, codec: codec, codec_state: codec_state} = meta, key, opts) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)
    now = now()

    with_retry(meta, :read, fn ->
      query =
        from(c in table,
          where: c.key == ^encoded_key,
          select: c.expires_at
        )

      case repo.all(query, repo_opts) do
        [] ->
          wrap_error(Nebulex.KeyError, key: key, reason: :not_found)

        [nil] ->
          {:ok, :infinity}

        [expires_at] when expires_at > now ->
          {:ok, expires_at - now}

        [_expires_at] ->
          maybe_lazy_delete(meta, encoded_key, now, repo_opts)
          wrap_error(Nebulex.KeyError, key: key, reason: :expired)
      end
    end)
  end

  @impl true
  def expire(
        %{repo: repo, table: table, codec: codec, codec_state: codec_state} = meta,
        key,
        ttl,
        opts
      ) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)
    now = now()
    exp = expires_at(now, apply_jitter(ttl, Keyword.get(opts, :ttl_jitter, meta.ttl_jitter)))

    with_retry(meta, :write, fn ->
      {count, _} =
        from(c in table,
          where: c.key == ^encoded_key and (is_nil(c.expires_at) or c.expires_at > ^now)
        )
        |> repo.update_all([set: [expires_at: exp, touched_at: now]], repo_opts)

      {:ok, count > 0}
    end)
  end

  @impl true
  def touch(%{repo: repo, table: table, codec: codec, codec_state: codec_state} = meta, key, opts) do
    encoded_key = codec.encode_key(key, codec_state)
    repo_opts = build_repo_opts(meta, opts)
    now = now()

    with_retry(meta, :write, fn ->
      {count, _} =
        from(c in table,
          where: c.key == ^encoded_key and (is_nil(c.expires_at) or c.expires_at > ^now)
        )
        |> repo.update_all([set: [touched_at: now]], repo_opts)

      {:ok, count > 0}
    end)
  end

  ## Nebulex.Adapter.Queryable

  @impl true
  def execute(_meta, %{op: :get_all, query: {:in, []}}, _opts), do: {:ok, []}

  def execute(_meta, %{op: op, query: {:in, []}}, _opts) when op in [:count_all, :delete_all],
    do: {:ok, 0}

  def execute(
        %{
          repo: repo,
          table: table,
          codec: codec,
          codec_state: codec_state,
          batch_size: batch_size
        } =
          meta,
        %{op: op, query: {:in, keys}, select: select},
        opts
      ) do
    repo_opts = build_repo_opts(meta, opts)
    now = now()

    encoded_keys =
      keys
      |> Enum.uniq()
      |> Enum.map(&codec.encode_key(&1, codec_state))

    retry_kind = if op == :delete_all, do: :delete_all, else: :read

    with_retry(meta, retry_kind, fn ->
      case op do
        :get_all ->
          results =
            encoded_keys
            |> Enum.chunk_every(batch_size)
            |> Enum.flat_map(fn chunk ->
              from(c in table,
                where: c.key in ^chunk and (is_nil(c.expires_at) or c.expires_at > ^now)
              )
              |> apply_select(select)
              |> repo.all(repo_opts)
              |> Enum.map(&project_row(&1, select, meta))
            end)

          {:ok, results}

        :count_all ->
          total =
            encoded_keys
            |> Enum.chunk_every(batch_size)
            |> Enum.reduce(0, fn chunk, acc ->
              count =
                from(c in table,
                  where: c.key in ^chunk and (is_nil(c.expires_at) or c.expires_at > ^now)
                )
                |> repo.aggregate(:count, repo_opts)

              acc + count
            end)

          {:ok, total}

        :delete_all ->
          total =
            encoded_keys
            |> Enum.chunk_every(batch_size)
            |> Enum.reduce(0, fn chunk, acc ->
              {deleted, _} =
                from(c in table, where: c.key in ^chunk)
                |> repo.delete_all(repo_opts)

              acc + deleted
            end)

          {:ok, total}
      end
    end)
  end

  def execute(meta, %{op: op, query: {:q, query_spec}, select: select}, opts) do
    repo_opts = build_repo_opts(meta, opts)
    now = now()
    ecto_query = build_ecto_query!(meta, op, query_spec, now)
    retry_kind = if op == :delete_all, do: :delete_all, else: :read

    with_retry(meta, retry_kind, fn ->
      run_ecto_query(meta, op, ecto_query, select, repo_opts)
    end)
  end

  @impl true
  def stream(_meta, %{query: {:in, []}}, _opts) do
    {:ok, Stream.map([], & &1)}
  end

  def stream(
        %{repo: repo, table: table, codec: codec, codec_state: codec_state} = meta,
        %{query: {:in, keys}, select: select},
        opts
      ) do
    max_entries = Keyword.fetch!(opts, :max_entries)
    repo_opts = build_repo_opts(meta, opts)

    stream =
      keys
      |> Stream.uniq()
      |> Stream.chunk_every(max_entries)
      |> Stream.flat_map(fn chunk ->
        now = now()
        encoded_keys = Enum.map(chunk, &codec.encode_key(&1, codec_state))

        with_retry!(meta, fn ->
          from(c in table,
            where: c.key in ^encoded_keys and (is_nil(c.expires_at) or c.expires_at > ^now)
          )
          |> apply_select(select)
          |> repo.all(repo_opts)
          |> Enum.map(&project_row(&1, select, meta))
        end)
      end)

    {:ok, stream}
  end

  def stream(meta, %{query: {:q, query_spec}, select: select}, opts) do
    max_entries = Keyword.fetch!(opts, :max_entries)
    repo_opts = build_repo_opts(meta, opts)
    now = now()
    ecto_query = build_ecto_query!(meta, :stream, query_spec, now)

    stream =
      if keyset_streamable?(query_spec, ecto_query) do
        keyset_stream(meta, ecto_query, select, max_entries, repo_opts)
      else
        offset_stream(meta, ecto_query, select, max_entries, repo_opts)
      end

    {:ok, stream}
  end

  ## Nebulex.Adapter.Transaction

  @impl true
  def transaction(%{repo: repo} = meta, fun, opts) do
    repo_opts = build_repo_opts(meta, opts)

    case repo.transact(fn -> {:ok, fun.()} end, repo_opts) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> wrap_error(Nebulex.Error, reason: reason)
    end
  end

  @impl true
  def in_transaction?(%{repo: repo}, _opts) do
    {:ok, repo.in_transaction?()}
  end

  ## Query building & execution helpers

  defp build_ecto_query!(%{table: table}, :delete_all, nil, _now) do
    from(c in table)
  end

  defp build_ecto_query!(%{table: table}, _op, nil, now) do
    from(c in table, where: is_nil(c.expires_at) or c.expires_at > ^now)
  end

  defp build_ecto_query!(%{table: table}, _op, :expired, now) do
    from(c in table, where: not is_nil(c.expires_at) and c.expires_at <= ^now)
  end

  defp build_ecto_query!(
         %{table: table, codec: codec, codec_state: codec_state},
         op,
         {:prefix, prefix},
         now
       )
       when is_binary(prefix) do
    if function_exported?(codec, :prefix_bounds, 2) do
      base =
        if op == :delete_all do
          from(c in table)
        else
          from(c in table, where: is_nil(c.expires_at) or c.expires_at > ^now)
        end

      Query.apply_prefix(base, prefix, codec, codec_state)
    else
      raise Nebulex.QueryError,
        query: {:prefix, prefix},
        message: "codec #{inspect(codec)} does not implement prefix_bounds/2"
    end
  end

  defp build_ecto_query!(_meta, op, %Ecto.Query{select: select} = ecto_query, _now)
       when op in [:get_all, :stream] and not is_nil(select) do
    raise Nebulex.QueryError,
      query: ecto_query,
      message:
        "custom %Ecto.Query{} must not include a :select clause; " <>
          "use Nebulex's :select option instead (:key, :value, {:key, :value}, or :entry)"
  end

  defp build_ecto_query!(_meta, _op, %Ecto.Query{} = ecto_query, _now) do
    ecto_query
  end

  defp build_ecto_query!(_meta, _op, other, _now) do
    raise Nebulex.QueryError, query: other
  end

  defp run_ecto_query(%{repo: repo} = meta, :get_all, ecto_query, select, repo_opts) do
    rows =
      ecto_query
      |> apply_select(select)
      |> repo.all(repo_opts)
      |> Enum.map(&project_row(&1, select, meta))

    {:ok, rows}
  end

  defp run_ecto_query(%{repo: repo}, :count_all, ecto_query, _select, repo_opts) do
    count = repo.aggregate(ecto_query, :count, repo_opts)
    {:ok, count}
  end

  defp run_ecto_query(%{repo: repo}, :delete_all, ecto_query, _select, repo_opts) do
    {deleted, _} = repo.delete_all(ecto_query, repo_opts)
    {:ok, deleted}
  end

  defp apply_select(query, {:key, :value}), do: select(query, [c], {c.key, c.value})
  defp apply_select(query, :key), do: select(query, [c], c.key)
  defp apply_select(query, :value), do: select(query, [c], c.value)

  defp apply_select(query, :entry) do
    select(query, [c], {c.key, c.value, c.expires_at, c.touched_at})
  end

  defp project_row({k, v}, {:key, :value}, %{codec: codec, codec_state: state} = meta) do
    {codec.decode_key(k, state), decode_value(meta, v)}
  end

  defp project_row(k, :key, %{codec: codec, codec_state: state}) do
    codec.decode_key(k, state)
  end

  defp project_row(v, :value, meta) do
    decode_value(meta, v)
  end

  defp project_row({k, v, exp, touched}, :entry, %{codec: codec, codec_state: state} = meta) do
    %Entry{
      key: codec.decode_key(k, state),
      value: decode_value(meta, v),
      expires_at: exp,
      touched_at: touched
    }
  end

  ## Streaming helpers

  defp keyset_streamable?(%Ecto.Query{order_bys: order_bys, limit: limit, offset: offset}, _) do
    order_bys == [] and is_nil(limit) and is_nil(offset)
  end

  defp keyset_streamable?(_query_spec, _ecto_query), do: true

  defp keyset_stream(%{repo: repo} = meta, base_query, select, max_entries, repo_opts) do
    Stream.resource(
      fn -> :start end,
      fn
        :halt ->
          {:halt, :halt}

        cursor ->
          page_query =
            base_query
            |> maybe_after_cursor(cursor)
            |> order_by([c], asc: c.key)
            |> limit(^max_entries)
            |> apply_stream_select(select)

          case with_retry!(meta, fn -> repo.all(page_query, repo_opts) end) do
            [] ->
              {:halt, :halt}

            rows ->
              next_cursor =
                if length(rows) < max_entries do
                  :halt
                else
                  {:after, extract_raw_key(List.last(rows), select)}
                end

              items = Enum.map(rows, &project_stream_row(&1, select, meta))
              {items, next_cursor}
          end
      end,
      fn _ -> :ok end
    )
  end

  defp offset_stream(meta, %Ecto.Query{limit: limit} = query, select, _max, repo_opts)
       when not is_nil(limit) do
    single_query_stream(meta, query, select, repo_opts)
  end

  defp offset_stream(%{repo: repo} = meta, query, select, max_entries, repo_opts) do
    case extract_initial_offset(query) do
      {:ok, initial_offset} ->
        base_query = exclude(query, :offset)

        Stream.resource(
          fn -> initial_offset end,
          fn
            :halt ->
              {:halt, :halt}

            current_offset ->
              page =
                with_retry!(meta, fn ->
                  base_query
                  |> limit(^max_entries)
                  |> offset(^current_offset)
                  |> apply_select(select)
                  |> repo.all(repo_opts)
                end)

              case page do
                [] ->
                  {:halt, :halt}

                rows ->
                  next =
                    if length(rows) < max_entries, do: :halt, else: current_offset + max_entries

                  {Enum.map(rows, &project_row(&1, select, meta)), next}
              end
          end,
          fn _ -> :ok end
        )

      :dynamic ->
        single_query_stream(meta, query, select, repo_opts)
    end
  end

  defp single_query_stream(%{repo: repo} = meta, query, select, repo_opts) do
    Stream.resource(
      fn -> :start end,
      fn
        :start ->
          rows =
            with_retry!(meta, fn ->
              query
              |> apply_select(select)
              |> repo.all(repo_opts)
              |> Enum.map(&project_row(&1, select, meta))
            end)

          {rows, :halt}

        :halt ->
          {:halt, :halt}
      end,
      fn _ -> :ok end
    )
  end

  defp extract_initial_offset(%Ecto.Query{offset: nil}), do: {:ok, 0}

  defp extract_initial_offset(%Ecto.Query{offset: %Ecto.Query.QueryExpr{expr: n}})
       when is_integer(n) and n >= 0 do
    {:ok, n}
  end

  defp extract_initial_offset(%Ecto.Query{
         offset: %Ecto.Query.QueryExpr{expr: {:^, _, [0]}, params: [{n, _}]}
       })
       when is_integer(n) and n >= 0 do
    {:ok, n}
  end

  defp extract_initial_offset(%Ecto.Query{}), do: :dynamic

  defp maybe_after_cursor(query, :start), do: query
  defp maybe_after_cursor(query, {:after, last_key}), do: where(query, [c], c.key > ^last_key)

  defp apply_stream_select(query, :value), do: select(query, [c], {c.key, c.value})
  defp apply_stream_select(query, select), do: apply_select(query, select)

  defp extract_raw_key(raw_key, :key), do: raw_key
  defp extract_raw_key({raw_key, _v}, :value), do: raw_key
  defp extract_raw_key({raw_key, _v}, {:key, :value}), do: raw_key
  defp extract_raw_key({raw_key, _v, _exp, _touched}, :entry), do: raw_key

  defp project_stream_row({_raw_key, v}, :value, meta) do
    decode_value(meta, v)
  end

  defp project_stream_row(row, select, meta), do: project_row(row, select, meta)

  ## Value Serialization & Compression Helpers

  defp encode_value(%{codec: codec, codec_state: state, compression: default_comp}, value, opts) do
    comp = resolve_runtime_compression(default_comp, opts)
    value |> codec.encode_value(state) |> Compressor.wrap(comp)
  end

  defp decode_value(%{codec: codec, codec_state: state, compression: comp}, raw) do
    raw |> Compressor.unwrap(comp) |> codec.decode_value(state)
  end

  defp resolve_runtime_compression(default_comp, []), do: default_comp

  defp resolve_runtime_compression(default_comp, opts) do
    case Keyword.fetch(opts, :compression) do
      {:ok, override} -> Compressor.resolve!(override)
      :error -> default_comp
    end
  end

  ## Resilience, TTL & Options Helpers

  defp maybe_lazy_delete(%{lazy_delete: false}, _encoded_key, _now, _repo_opts), do: :ok

  defp maybe_lazy_delete(
         %{repo: repo, table: table, dialect: dialect},
         encoded_key,
         now,
         repo_opts
       ) do
    from(c in table,
      where: c.key == ^encoded_key and not is_nil(c.expires_at) and c.expires_at <= ^now
    )
    |> repo.delete_all(repo_opts)

    :ok
  rescue
    e ->
      if dialect.retryable_error?(e), do: :ok, else: reraise(e, __STACKTRACE__)
  end

  defp with_retry(%{busy_retries: 0, on_busy: :error}, _kind, fun) do
    fun.()
  end

  defp with_retry(meta, kind, fun) do
    do_with_retry(meta, kind, fun, meta.busy_retries)
  end

  defp do_with_retry(meta, kind, fun, attempts_left) do
    fun.()
  rescue
    e ->
      cond do
        not meta.dialect.retryable_error?(e) ->
          reraise e, __STACKTRACE__

        attempts_left > 0 ->
          Process.sleep(:rand.uniform(meta.busy_backoff_ms))
          do_with_retry(meta, kind, fun, attempts_left - 1)

        meta.on_busy == :drop and kind in [:write, :delete, :delete_all] ->
          Logger.warning(
            "Nebulex.Adapters.SQL #{kind} dropped on #{inspect(meta.table)}, database stayed busy"
          )

          case kind do
            :delete -> :ok
            :delete_all -> {:ok, 0}
            :write -> {:ok, false}
          end

        true ->
          wrap_error(Nebulex.Error, reason: e)
      end
  end

  defp with_retry!(%{busy_retries: 0}, fun), do: fun.()

  defp with_retry!(meta, fun) do
    do_with_retry!(meta, fun, meta.busy_retries)
  end

  defp do_with_retry!(meta, fun, attempts_left) do
    fun.()
  rescue
    e ->
      if meta.dialect.retryable_error?(e) and attempts_left > 0 do
        Process.sleep(:rand.uniform(meta.busy_backoff_ms))
        do_with_retry!(meta, fun, attempts_left - 1)
      else
        reraise e, __STACKTRACE__
      end
  end

  defp resolve_ttl(meta, ttl, opts) do
    jitter = Keyword.get(opts, :ttl_jitter, meta.ttl_jitter)
    apply_jitter(ttl, jitter)
  end

  defp apply_jitter(:infinity, _jitter), do: :infinity
  defp apply_jitter(0, _jitter), do: 0
  defp apply_jitter(ttl, nil), do: ttl

  defp apply_jitter(ttl, jitter) when is_integer(ttl) and ttl > 0 and is_number(jitter) do
    cond do
      jitter <= 0 ->
        ttl

      jitter > 1 ->
        raise ArgumentError, "expected :ttl_jitter in 0.0..1.0, got: #{inspect(jitter)}"

      true ->
        spread = round(ttl * jitter)
        if spread > 0, do: ttl + :rand.uniform(spread), else: ttl
    end
  end

  defp expires_at(_now, :infinity), do: nil
  defp expires_at(now, ttl) when is_integer(ttl), do: now + ttl

  defp alive_entry?(nil, _now), do: true
  defp alive_entry?(expires_at, now), do: expires_at > now

  defp build_repo_opts(%{repo_opts: base}, []), do: base

  defp build_repo_opts(%{repo_opts: base}, opts) do
    merge_runtime_repo_opts(base, opts)
  end

  defp build_upsert_opts(%{upsert_opts: base}, []), do: base

  defp build_upsert_opts(%{upsert_opts: base}, opts) do
    merge_runtime_repo_opts(base, opts)
  end

  defp build_insert_nothing_opts(%{insert_nothing_opts: base}, []), do: base

  defp build_insert_nothing_opts(%{insert_nothing_opts: base}, opts) do
    merge_runtime_repo_opts(base, opts)
  end

  defp build_write_tx_opts(%{write_tx_opts: base}, []), do: base

  defp build_write_tx_opts(%{write_tx_opts: base}, opts) do
    merge_runtime_repo_opts(base, opts)
  end

  defp merge_runtime_repo_opts(base, opts) do
    base
    |> maybe_merge_opt(opts, :timeout)
    |> maybe_merge_repo_opts(opts)
  end

  defp maybe_merge_opt(acc, opts, key) do
    case Keyword.fetch(opts, key) do
      {:ok, val} -> Keyword.put(acc, key, val)
      :error -> acc
    end
  end

  defp maybe_merge_repo_opts(acc, opts) do
    case Keyword.fetch(opts, :repo_opts) do
      {:ok, extra} when is_list(extra) -> Keyword.merge(acc, extra)
      _ -> acc
    end
  end

  defp maybe_put_prefix(opts, nil), do: opts
  defp maybe_put_prefix(opts, prefix), do: Keyword.put_new(opts, :prefix, prefix)

  defp now, do: Time.now()
end
