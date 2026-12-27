defmodule Nebulex.Adapters.Ecto.Migration do
  @moduledoc """
  Migration helper for creating and dropping the `Nebulex.Adapters.Ecto` cache table.

  ## Usage

      defmodule MyApp.Repo.Migrations.CreateNebulexCache do
        use Ecto.Migration

        def up do
          Nebulex.Adapters.Ecto.Migration.up()
        end

        def down do
          Nebulex.Adapters.Ecto.Migration.down()
        end
      end

  ## Options

    * `:table` - Table name as a string or atom. Defaults to `"nebulex_cache"`.
    * `:prefix` - Optional database schema prefix (e.g., `"public"` or `"cache"`).
    * `:unlogged` - (PostgreSQL only) Creates the table as `UNLOGGED` to skip WAL
      overhead for significantly faster writes. Defaults to `true`.
    * `:fillfactor` - (PostgreSQL only) Sets table `fillfactor` to encourage HOT
      updates on cache overwrites. Defaults to `90`. Pass `nil` to omit.
    * `:key_type` - Column type for `:key`. Defaults to `:binary`.
    * `:touched_at_index` - Creates an index on `:touched_at`. Enable this if you
      use `:max_size` eviction. Defaults to `false`.
  """

  import Ecto.Migration

  @default_table "nebulex_cache"

  @doc """
  Creates the cache table and indexes.
  """
  @spec up(keyword()) :: :ok
  def up(opts \\ []) do
    table = Keyword.get(opts, :table, @default_table)
    prefix = Keyword.get(opts, :prefix)
    key_type = Keyword.get(opts, :key_type, :binary)
    unlogged = Keyword.get(opts, :unlogged, true)
    fillfactor = Keyword.get(opts, :fillfactor, 90)
    touched_at_index = Keyword.get(opts, :touched_at_index, false)
    adapter = repo().__adapter__()

    table_opts = [primary_key: false] ++ if(prefix, do: [prefix: prefix], else: [])

    create_if_not_exists table(table, table_opts) do
      add(:key, key_type, primary_key: true, null: false)
      add(:value, :binary, null: false)
      add(:expires_at, :bigint, null: true)
      add(:touched_at, :bigint, null: false)
    end

    if adapter == Ecto.Adapters.Postgres do
      qualified = qualified_table(table, prefix)

      if unlogged do
        execute("ALTER TABLE #{qualified} SET UNLOGGED")
      end

      if is_integer(fillfactor) and fillfactor in 10..100 do
        execute("ALTER TABLE #{qualified} SET (fillfactor = #{fillfactor})")
      end
    end

    expires_index_opts =
      index_opts(prefix) ++
        if adapter in [Ecto.Adapters.Postgres, Ecto.Adapters.SQLite3] do
          [where: "expires_at IS NOT NULL"]
        else
          []
        end

    create_if_not_exists(index(table, [:expires_at], expires_index_opts))

    if touched_at_index do
      create_if_not_exists(index(table, [:touched_at], index_opts(prefix)))
    end

    :ok
  end

  @doc """
  Drops the cache table.
  """
  @spec down(keyword()) :: :ok
  def down(opts \\ []) do
    table = Keyword.get(opts, :table, @default_table)
    prefix = Keyword.get(opts, :prefix)
    table_opts = if(prefix, do: [prefix: prefix], else: [])

    drop_if_exists(table(table, table_opts))
    :ok
  end

  defp index_opts(nil), do: []
  defp index_opts(prefix), do: [prefix: prefix]

  defp qualified_table(table, nil), do: quote_ident(to_string(table))

  defp qualified_table(table, prefix),
    do: "#{quote_ident(to_string(prefix))}.#{quote_ident(to_string(table))}"

  defp quote_ident(name) do
    escaped = String.replace(name, "\"", "\"\"")
    ~s("#{escaped}")
  end
end
