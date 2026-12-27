defmodule Nebulex.Adapters.Ecto.Dialect do
  @moduledoc """
  Database dialect behaviour for `Nebulex.Adapters.Ecto`.

  Automatically selected from `repo.__adapter__/0`:

    * `Ecto.Adapters.Postgres` -> `Nebulex.Adapters.Ecto.Dialect.Postgres`
    * `Ecto.Adapters.SQLite3` -> `Nebulex.Adapters.Ecto.Dialect.SQLite`
    * Any other Ecto SQL adapter (MyXQL, TDS, CockroachDB, etc.) ->
      `Nebulex.Adapters.Ecto.Dialect.Generic`

  You can also pass a custom `:dialect` module in cache configuration to add
  tailored SQL optimizations for any other Ecto adapter.
  """

  import Ecto.Query

  @callback supports_returning?() :: boolean()
  @callback supports_conditional_upsert?() :: boolean()
  @callback conflict_target(ecto_adapter :: module()) :: [:key] | nil
  @callback write_transaction_opts() :: keyword()
  @callback default_batch_size() :: pos_integer()
  @callback default_busy_retries() :: non_neg_integer()
  @callback lock_for_update(Ecto.Query.t()) :: Ecto.Query.t()
  @callback retryable_error?(Exception.t()) :: boolean()
  @callback delete_overflow(module(), Ecto.Queryable.t(), pos_integer(), keyword()) ::
              non_neg_integer()

  @doc """
  Detects the appropriate dialect module for the given Ecto repository.
  """
  @spec detect(module()) :: module()
  def detect(repo) when is_atom(repo) do
    case repo.__adapter__() do
      Ecto.Adapters.Postgres -> __MODULE__.Postgres
      Ecto.Adapters.SQLite3 -> __MODULE__.SQLite
      _ -> __MODULE__.Generic
    end
  end

  @doc """
  Builds the standard `ON CONFLICT (key) DO UPDATE ... WHERE expired` query
  used by dialects that support conditional upserts (PostgreSQL and SQLite).
  """
  @spec put_new_conflict_query(Ecto.Queryable.t(), integer()) :: Ecto.Query.t()
  def put_new_conflict_query(source, now) do
    from(c in source,
      where: not is_nil(c.expires_at) and c.expires_at <= ^now,
      update: [
        set: [
          value: fragment("EXCLUDED.value"),
          expires_at: fragment("EXCLUDED.expires_at"),
          touched_at: fragment("EXCLUDED.touched_at")
        ]
      ]
    )
  end

  @doc """
  Builds the standard `ON CONFLICT (key) DO UPDATE` query that preserves an
  alive entry's `expires_at` while replacing an expired entry's `expires_at`.
  """
  @spec keep_ttl_conflict_query(Ecto.Queryable.t(), integer()) :: Ecto.Query.t()
  def keep_ttl_conflict_query(source, now) do
    from(c in source,
      update: [
        set: [
          value: fragment("EXCLUDED.value"),
          touched_at: fragment("EXCLUDED.touched_at"),
          expires_at:
            fragment(
              "CASE WHEN ? IS NULL OR ? > ? THEN ? ELSE EXCLUDED.expires_at END",
              c.expires_at,
              c.expires_at,
              ^now,
              c.expires_at
            )
        ]
      ]
    )
  end
end

defmodule Nebulex.Adapters.Ecto.Dialect.Postgres do
  @moduledoc """
  PostgreSQL dialect for `Nebulex.Adapters.Ecto`.
  """

  @behaviour Nebulex.Adapters.Ecto.Dialect

  import Ecto.Query

  @impl true
  def supports_returning?, do: true

  @impl true
  def supports_conditional_upsert?, do: true

  @impl true
  def conflict_target(_ecto_adapter), do: [:key]

  @impl true
  def write_transaction_opts, do: []

  @impl true
  def default_batch_size, do: 5_000

  @impl true
  def default_busy_retries, do: 0

  @impl true
  def lock_for_update(query), do: lock(query, "FOR UPDATE")

  @impl true
  def retryable_error?(_exception), do: false

  @impl true
  def delete_overflow(repo, source, max_size, repo_opts) do
    overflow =
      from(s in source,
        select: s.key,
        order_by: [desc: s.touched_at, desc: s.key],
        offset: ^max_size
      )

    {deleted, _} =
      from(c in source, where: c.key in subquery(overflow))
      |> repo.delete_all(repo_opts)

    deleted
  end
end

defmodule Nebulex.Adapters.Ecto.Dialect.SQLite do
  @moduledoc """
  SQLite (`ecto_sqlite3` / `exqlite`) dialect for `Nebulex.Adapters.Ecto`.

  Uses `BEGIN IMMEDIATE` for read-modify-write transactions so SQLite's native
  `busy_timeout` handles writer serialization instead of immediately failing
  with `SQLITE_BUSY` on read-to-write lock upgrades, plus bounded jittered
  retries for any remaining lock contention.
  """

  @behaviour Nebulex.Adapters.Ecto.Dialect

  import Ecto.Query

  @impl true
  def supports_returning?, do: true

  @impl true
  def supports_conditional_upsert?, do: true

  @impl true
  def conflict_target(_ecto_adapter), do: [:key]

  @impl true
  def write_transaction_opts, do: [mode: :immediate]

  @impl true
  def default_batch_size, do: 500

  @impl true
  def default_busy_retries, do: 20

  @impl true
  def lock_for_update(query), do: query

  @impl true
  def retryable_error?(%{__struct__: Exqlite.Error, message: msg}) when is_binary(msg) do
    msg == "Database busy" or String.contains?(msg, "database is locked") or
      String.contains?(msg, "Database busy")
  end

  def retryable_error?(_exception), do: false

  @impl true
  def delete_overflow(repo, source, max_size, repo_opts) do
    # SQLite requires LIMIT before OFFSET.
    overflow =
      from(s in source,
        select: s.key,
        order_by: [desc: s.touched_at, desc: s.key],
        limit: -1,
        offset: ^max_size
      )

    {deleted, _} =
      from(c in source, where: c.key in subquery(overflow))
      |> repo.delete_all(repo_opts)

    deleted
  end
end

defmodule Nebulex.Adapters.Ecto.Dialect.Generic do
  @moduledoc """
  Portable Ecto SQL dialect for adapters without PostgreSQL/SQLite-specific
  extensions (e.g., MySQL/MyXQL, MariaDB, TDS, CockroachDB).
  """

  @behaviour Nebulex.Adapters.Ecto.Dialect

  import Ecto.Query

  @impl true
  def supports_returning?, do: false

  @impl true
  def supports_conditional_upsert?, do: false

  @impl true
  def conflict_target(Ecto.Adapters.MyXQL), do: nil
  def conflict_target(_ecto_adapter), do: [:key]

  @impl true
  def write_transaction_opts, do: []

  @impl true
  def default_batch_size, do: 1_000

  @impl true
  def default_busy_retries, do: 0

  @impl true
  def lock_for_update(query), do: lock(query, "FOR UPDATE")

  @impl true
  def retryable_error?(_exception), do: false

  @impl true
  def delete_overflow(repo, source, max_size, repo_opts) do
    keys =
      from(s in source,
        select: s.key,
        order_by: [desc: s.touched_at, desc: s.key],
        limit: 1_000_000,
        offset: ^max_size
      )
      |> repo.all(repo_opts)

    keys
    |> Enum.chunk_every(1_000)
    |> Enum.reduce(0, fn chunk, acc ->
      {deleted, _} =
        from(c in source, where: c.key in ^chunk)
        |> repo.delete_all(repo_opts)

      acc + deleted
    end)
  end
end
