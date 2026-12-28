defmodule NebulexSQL.Test.PostgresRepo do
  use Ecto.Repo,
    otp_app: :nebulex_sql,
    adapter: Ecto.Adapters.Postgres
end

defmodule NebulexSQL.Test.SQLiteRepo do
  use Ecto.Repo,
    otp_app: :nebulex_sql,
    adapter: Ecto.Adapters.SQLite3
end

defmodule NebulexSQL.Test.PostgresCache do
  use Nebulex.Cache,
    otp_app: :nebulex_sql,
    adapter: Nebulex.Adapters.SQL
end

defmodule NebulexSQL.Test.SQLiteCache do
  use Nebulex.Cache,
    otp_app: :nebulex_sql,
    adapter: Nebulex.Adapters.SQL
end

defmodule NebulexSQL.Test.GenericCache do
  use Nebulex.Cache,
    otp_app: :nebulex_sql,
    adapter: Nebulex.Adapters.SQL
end

defmodule NebulexSQL.Test.PrefixedPostgresCache do
  use Nebulex.Cache,
    otp_app: :nebulex_sql,
    adapter: Nebulex.Adapters.SQL
end

defmodule NebulexSQL.Test.CompressedPostgresCache do
  use Nebulex.Cache,
    otp_app: :nebulex_sql,
    adapter: Nebulex.Adapters.SQL
end

defmodule NebulexSQL.Test.CreateCacheMigration do
  use Ecto.Migration

  def up do
    Nebulex.Adapters.SQL.Migration.up(touched_at_index: true)
  end

  def down do
    Nebulex.Adapters.SQL.Migration.down()
  end
end

defmodule NebulexSQL.Test.CreatePrefixedCacheMigration do
  use Ecto.Migration

  def up do
    execute("CREATE SCHEMA IF NOT EXISTS cache_ns")
    Nebulex.Adapters.SQL.Migration.up(prefix: "cache_ns", unlogged: true, fillfactor: 85)
  end

  def down do
    Nebulex.Adapters.SQL.Migration.down(prefix: "cache_ns")
  end
end
