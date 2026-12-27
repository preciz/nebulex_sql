defmodule NebulexEcto.Test.PostgresRepo do
  use Ecto.Repo,
    otp_app: :nebulex_ecto,
    adapter: Ecto.Adapters.Postgres
end

defmodule NebulexEcto.Test.SQLiteRepo do
  use Ecto.Repo,
    otp_app: :nebulex_ecto,
    adapter: Ecto.Adapters.SQLite3
end

defmodule NebulexEcto.Test.PostgresCache do
  use Nebulex.Cache,
    otp_app: :nebulex_ecto,
    adapter: Nebulex.Adapters.Ecto
end

defmodule NebulexEcto.Test.SQLiteCache do
  use Nebulex.Cache,
    otp_app: :nebulex_ecto,
    adapter: Nebulex.Adapters.Ecto
end

defmodule NebulexEcto.Test.GenericCache do
  use Nebulex.Cache,
    otp_app: :nebulex_ecto,
    adapter: Nebulex.Adapters.Ecto
end

defmodule NebulexEcto.Test.PrefixedPostgresCache do
  use Nebulex.Cache,
    otp_app: :nebulex_ecto,
    adapter: Nebulex.Adapters.Ecto
end

defmodule NebulexEcto.Test.CompressedPostgresCache do
  use Nebulex.Cache,
    otp_app: :nebulex_ecto,
    adapter: Nebulex.Adapters.Ecto
end

defmodule NebulexEcto.Test.CreateCacheMigration do
  use Ecto.Migration

  def up do
    Nebulex.Adapters.Ecto.Migration.up(touched_at_index: true)
  end

  def down do
    Nebulex.Adapters.Ecto.Migration.down()
  end
end

defmodule NebulexEcto.Test.CreatePrefixedCacheMigration do
  use Ecto.Migration

  def up do
    execute("CREATE SCHEMA IF NOT EXISTS cache_ns")
    Nebulex.Adapters.Ecto.Migration.up(prefix: "cache_ns", unlogged: true, fillfactor: 85)
  end

  def down do
    Nebulex.Adapters.Ecto.Migration.down(prefix: "cache_ns")
  end
end
