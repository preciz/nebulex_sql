import Config

config :logger, level: :warning

config :nebulex_ecto, ecto_repos: [NebulexEcto.Test.PostgresRepo, NebulexEcto.Test.SQLiteRepo]

config :nebulex_ecto, NebulexEcto.Test.PostgresRepo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", ""),
  hostname: System.get_env("PGHOST", "localhost"),
  database: System.get_env("PGDATABASE", "nebulex_ecto_test"),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 20,
  log: false

config :nebulex_ecto, NebulexEcto.Test.SQLiteRepo,
  database: Path.expand("../tmp/test.db", __DIR__),
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: 10,
  journal_mode: :wal,
  log: false

config :nebulex_ecto, NebulexEcto.Test.PostgresCache,
  repo: NebulexEcto.Test.PostgresRepo,
  table: "nebulex_cache",
  repo_opts: [log: false]

config :nebulex_ecto, NebulexEcto.Test.SQLiteCache,
  repo: NebulexEcto.Test.SQLiteRepo,
  table: "nebulex_cache",
  repo_opts: [log: false]

config :nebulex_ecto, NebulexEcto.Test.GenericCache,
  repo: NebulexEcto.Test.PostgresRepo,
  table: "nebulex_cache",
  dialect: Nebulex.Adapters.Ecto.Dialect.Generic,
  repo_opts: [log: false]

config :nebulex_ecto, NebulexEcto.Test.PrefixedPostgresCache,
  repo: NebulexEcto.Test.PostgresRepo,
  table: "nebulex_cache",
  prefix: "cache_ns",
  repo_opts: [log: false]

config :nebulex_ecto, NebulexEcto.Test.CompressedPostgresCache,
  repo: NebulexEcto.Test.PostgresRepo,
  table: "nebulex_cache",
  codec_opts: [compress: true, decode_opts: [:safe]],
  default_ttl: :timer.seconds(60),
  ttl_jitter: 0.25,
  repo_opts: [log: false]
