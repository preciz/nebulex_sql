import Config

config :logger, level: :warning

config :nebulex_sql, ecto_repos: [NebulexSQL.Test.PostgresRepo, NebulexSQL.Test.SQLiteRepo]

config :nebulex_sql, NebulexSQL.Test.PostgresRepo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", ""),
  hostname: System.get_env("PGHOST", "localhost"),
  database: System.get_env("PGDATABASE", "nebulex_sql_test"),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 20,
  log: false

config :nebulex_sql, NebulexSQL.Test.SQLiteRepo,
  database: Path.expand("../tmp/test.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10,
  journal_mode: :wal,
  log: false

config :nebulex_sql, NebulexSQL.Test.PostgresCache,
  repo: NebulexSQL.Test.PostgresRepo,
  table: "nebulex_cache",
  repo_opts: [log: false]

config :nebulex_sql, NebulexSQL.Test.SQLiteCache,
  repo: NebulexSQL.Test.SQLiteRepo,
  table: "nebulex_cache",
  repo_opts: [log: false]

config :nebulex_sql, NebulexSQL.Test.GenericCache,
  repo: NebulexSQL.Test.PostgresRepo,
  table: "nebulex_cache",
  dialect: Nebulex.Adapters.SQL.Dialect.Generic,
  repo_opts: [log: false]

config :nebulex_sql, NebulexSQL.Test.PrefixedPostgresCache,
  repo: NebulexSQL.Test.PostgresRepo,
  table: "nebulex_cache",
  prefix: "cache_ns",
  repo_opts: [log: false]

config :nebulex_sql, NebulexSQL.Test.CompressedPostgresCache,
  repo: NebulexSQL.Test.PostgresRepo,
  table: "nebulex_cache",
  codec: {Nebulex.Adapters.SQL.Codec.Default, decode_opts: [:safe]},
  compression: true,
  default_ttl: :timer.seconds(60),
  ttl_jitter: 0.25,
  repo_opts: [log: false]
