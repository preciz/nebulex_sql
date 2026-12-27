File.mkdir_p!(Path.expand("../tmp", __DIR__))
File.rm_rf!(Path.expand("../tmp/test.db", __DIR__))
File.rm_rf!(Path.expand("../tmp/test.db-wal", __DIR__))
File.rm_rf!(Path.expand("../tmp/test.db-shm", __DIR__))

ExUnit.start()

alias NebulexEcto.Test.{
  CompressedPostgresCache,
  CreateCacheMigration,
  CreatePrefixedCacheMigration,
  GenericCache,
  PostgresCache,
  PostgresRepo,
  PrefixedPostgresCache,
  SQLiteCache,
  SQLiteRepo
}

{:ok, _} = PostgresRepo.start_link()
{:ok, _} = SQLiteRepo.start_link()

# Run migrations on both Postgres and SQLite
Ecto.Migrator.up(PostgresRepo, 1, CreateCacheMigration, log: false)
Ecto.Migrator.up(PostgresRepo, 2, CreatePrefixedCacheMigration, log: false)
Ecto.Migrator.up(SQLiteRepo, 1, CreateCacheMigration, log: false)

# Start test caches
{:ok, _} = PostgresCache.start_link()
{:ok, _} = SQLiteCache.start_link()
{:ok, _} = GenericCache.start_link()
{:ok, _} = PrefixedPostgresCache.start_link()
{:ok, _} = CompressedPostgresCache.start_link()

Ecto.Adapters.SQL.Sandbox.mode(PostgresRepo, :manual)
Ecto.Adapters.SQL.Sandbox.mode(SQLiteRepo, :manual)
