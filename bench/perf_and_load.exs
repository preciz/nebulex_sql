# Benchmarks, EXPLAIN plan checks, and concurrency load tests for Nebulex.Adapters.Ecto.
#
# Run with:
#   mix run bench/perf_and_load.exs

Logger.configure(level: :warning)

defmodule Bench.PostgresRepo do
  use Ecto.Repo, otp_app: :nebulex_ecto, adapter: Ecto.Adapters.Postgres
end

defmodule Bench.SQLiteRepo do
  use Ecto.Repo, otp_app: :nebulex_ecto, adapter: Ecto.Adapters.SQLite3
end

defmodule Bench.PostgresCache do
  use Nebulex.Cache, otp_app: :nebulex_ecto, adapter: Nebulex.Adapters.Ecto
end

defmodule Bench.SQLiteCache do
  use Nebulex.Cache, otp_app: :nebulex_ecto, adapter: Nebulex.Adapters.Ecto
end

defmodule Bench.CreateTable do
  use Ecto.Migration
  def up, do: Nebulex.Adapters.Ecto.Migration.up(table: "bench_cache")
  def down, do: Nebulex.Adapters.Ecto.Migration.down(table: "bench_cache")
end

File.mkdir_p!("tmp")
sqlite_path = Path.expand("tmp/bench.db")
File.rm_rf!(sqlite_path)
File.rm_rf!(sqlite_path <> "-wal")
File.rm_rf!(sqlite_path <> "-shm")

Application.put_env(:nebulex_ecto, Bench.PostgresRepo,
  username: System.get_env("PGUSER", "postgres"),
  password: System.get_env("PGPASSWORD", ""),
  hostname: System.get_env("PGHOST", "localhost"),
  database: System.get_env("PGDATABASE", "nebulex_ecto_test"),
  pool_size: 32,
  log: false
)

Application.put_env(:nebulex_ecto, Bench.SQLiteRepo,
  database: sqlite_path,
  pool_size: 8,
  journal_mode: :wal,
  synchronous: :normal,
  cache_size: -64_000,
  temp_store: :memory,
  busy_timeout: 5_000,
  log: false
)

{:ok, _} = Bench.PostgresRepo.start_link()
{:ok, _} = Bench.SQLiteRepo.start_link()

Ecto.Migrator.down(Bench.PostgresRepo, 9001, Bench.CreateTable, log: false)
Ecto.Migrator.up(Bench.PostgresRepo, 9001, Bench.CreateTable, log: false)
Ecto.Migrator.up(Bench.SQLiteRepo, 9001, Bench.CreateTable, log: false)

{:ok, _} =
  Bench.PostgresCache.start_link(
    repo: Bench.PostgresRepo,
    table: "bench_cache",
    repo_opts: [log: false]
  )

{:ok, _} =
  Bench.SQLiteCache.start_link(
    repo: Bench.SQLiteRepo,
    table: "bench_cache",
    repo_opts: [log: false]
  )

# Seed 10,000 rows into each DB (100 with prefix "hot/", 9,900 with "cold/", plus 200 expired)
seed_entries =
  for i <- 1..100 do
    {"hot/#{String.pad_leading("#{i}", 4, "0")}", %{id: i, name: "item-#{i}", tags: [:a, :b, :c]}}
  end ++
    for i <- 1..9_900 do
      {"cold/#{String.pad_leading("#{i}", 5, "0")}", %{id: i, payload: "data-#{i}"}}
    end

IO.puts("\n=== Seeding 10,000 entries into Postgres & SQLite ===")

{pg_seed_us, :ok} =
  :timer.tc(fn -> Bench.PostgresCache.put_all!(seed_entries, ttl: :timer.hours(1)) end)

{sq_seed_us, :ok} =
  :timer.tc(fn -> Bench.SQLiteCache.put_all!(seed_entries, ttl: :timer.hours(1)) end)

IO.puts("Postgres put_all 10,000 rows: #{Float.round(pg_seed_us / 1000, 1)} ms")
IO.puts("SQLite   put_all 10,000 rows: #{Float.round(sq_seed_us / 1000, 1)} ms")

# Seed a raw binary value (64 KB) and a map value
raw_bin = :crypto.strong_rand_bytes(65_536)
map_val = %{user_id: 42, roles: [:admin, :editor], attrs: %{locale: "de", plan: "pro"}}
Bench.PostgresCache.put!("bin/64k", raw_bin, ttl: :timer.hours(1))
Bench.SQLiteCache.put!("bin/64k", raw_bin, ttl: :timer.hours(1))
Bench.PostgresCache.put!("map/1", map_val, ttl: :timer.hours(1))
Bench.SQLiteCache.put!("map/1", map_val, ttl: :timer.hours(1))

# Run ANALYZE so planner has fresh stats
Bench.PostgresRepo.query!("ANALYZE bench_cache")
Bench.SQLiteRepo.query!("ANALYZE bench_cache")

IO.puts("\n=== Query Plan Verification (10,000 rows) ===")
{low, high} = Nebulex.Adapters.Ecto.Codec.Default.prefix_bounds("hot/", [])
now = Nebulex.Time.now()

pg_plans = [
  {"PG point fetch", "EXPLAIN SELECT value, expires_at FROM bench_cache WHERE key = $1 LIMIT 1",
   [<<?b, "map/1">>]},
  {"PG prefix range",
   "EXPLAIN SELECT key, value FROM bench_cache WHERE (expires_at IS NULL OR expires_at > $1) AND key >= $2 AND key < $3",
   [now, low, high]},
  {"PG expired sweep",
   "EXPLAIN DELETE FROM bench_cache WHERE expires_at IS NOT NULL AND expires_at <= $1", [now]},
  {"PG keyset stream",
   "EXPLAIN SELECT key, value FROM bench_cache WHERE key > $1 ORDER BY key ASC LIMIT 200", [low]}
]

for {label, sql, params} <- pg_plans do
  %{rows: rows} = Bench.PostgresRepo.query!(sql, params)
  plan = Enum.map_join(rows, " | ", fn [line] -> String.trim(line) end)
  IO.puts("#{label}: #{plan}")
end

sq_plans = [
  {"SQLite point fetch",
   "EXPLAIN QUERY PLAN SELECT value, expires_at FROM bench_cache WHERE key = ? LIMIT 1",
   [<<?b, "map/1">>]},
  {"SQLite prefix range",
   "EXPLAIN QUERY PLAN SELECT key, value FROM bench_cache WHERE (expires_at IS NULL OR expires_at > ?) AND key >= ? AND key < ?",
   [now, low, high]},
  {"SQLite expired sweep",
   "EXPLAIN QUERY PLAN DELETE FROM bench_cache WHERE expires_at IS NOT NULL AND expires_at <= ?",
   [now]},
  {"SQLite keyset stream",
   "EXPLAIN QUERY PLAN SELECT key, value FROM bench_cache WHERE key > ? ORDER BY key ASC LIMIT 200",
   [low]}
]

for {label, sql, params} <- sq_plans do
  %{rows: rows} = Bench.SQLiteRepo.query!(sql, params)
  plan = Enum.map_join(rows, " | ", fn row -> Enum.at(row, 3) end)
  IO.puts("#{label}: #{plan}")
end

batch_50_keys = for i <- 1..50, do: "hot/#{String.pad_leading("#{i}", 4, "0")}"
batch_50_entries = for i <- 1..50, do: {"w/#{i}", %{i: i, s: "val"}}

IO.puts("\n=== Benchee Micro-benchmarks (Postgres vs SQLite) ===")

Benchee.run(
  %{
    "PG  fetch hit (map)" => fn -> Bench.PostgresCache.fetch("map/1") end,
    "PG  fetch hit (map, telemetry: false)" => fn ->
      Bench.PostgresCache.fetch("map/1", telemetry: false)
    end,
    "PG  fetch hit (64KB bin)" => fn -> Bench.PostgresCache.fetch("bin/64k") end,
    "PG  fetch miss" => fn -> Bench.PostgresCache.fetch("nope/missing") end,
    "PG  put overwrite (map)" => fn -> Bench.PostgresCache.put("map/1", map_val, ttl: 60_000) end,
    "PG  put_all (50)" => fn -> Bench.PostgresCache.put_all(batch_50_entries, ttl: 60_000) end,
    "PG  get_all (in: 50)" => fn -> Bench.PostgresCache.get_all(in: batch_50_keys) end,
    "PG  get_all (prefix 100/10k)" => fn ->
      Bench.PostgresCache.get_all(query: {:prefix, "hot/"})
    end,
    "PG  incr" => fn -> Bench.PostgresCache.incr(:bench_ctr, 1) end,
    "SQ  fetch hit (map)" => fn -> Bench.SQLiteCache.fetch("map/1") end,
    "SQ  fetch hit (map, telemetry: false)" => fn ->
      Bench.SQLiteCache.fetch("map/1", telemetry: false)
    end,
    "SQ  fetch hit (64KB bin)" => fn -> Bench.SQLiteCache.fetch("bin/64k") end,
    "SQ  fetch miss" => fn -> Bench.SQLiteCache.fetch("nope/missing") end,
    "SQ  put overwrite (map)" => fn -> Bench.SQLiteCache.put("map/1", map_val, ttl: 60_000) end,
    "SQ  put_all (50)" => fn -> Bench.SQLiteCache.put_all(batch_50_entries, ttl: 60_000) end,
    "SQ  get_all (in: 50)" => fn -> Bench.SQLiteCache.get_all(in: batch_50_keys) end,
    "SQ  get_all (prefix 100/10k)" => fn ->
      Bench.SQLiteCache.get_all(query: {:prefix, "hot/"})
    end,
    "SQ  incr" => fn -> Bench.SQLiteCache.incr(:bench_ctr, 1) end
  },
  warmup: 0.5,
  time: 1.5,
  print: [configuration: false]
)

# Concurrency load test helper
run_load = fn label, cache, workers, ops_per_worker ->
  cache.delete!(:load_ctr)

  {total_us, results} =
    :timer.tc(fn ->
      1..workers
      |> Enum.map(fn w ->
        Task.async(fn ->
          latencies =
            for op <- 1..ops_per_worker do
              {us, res} =
                :timer.tc(fn ->
                  case rem(op, 10) do
                    n when n in 0..5 ->
                      cache.fetch("hot/#{String.pad_leading("#{rem(op + w, 100) + 1}", 4, "0")}")

                    6 ->
                      cache.put("load/#{w}/#{rem(op, 20)}", %{w: w, op: op}, ttl: 60_000)

                    7 ->
                      cache.has_key?("hot/0001")

                    8 ->
                      cache.incr(:load_ctr, 1)

                    9 ->
                      cache.put_new("load_new/#{w}/#{op}", op, ttl: 60_000)
                  end
                end)

              err =
                case res do
                  :ok -> 0
                  {:ok, _} -> 0
                  {:error, %Nebulex.KeyError{}} -> 0
                  other -> {:err, other}
                end

              {us, err}
            end

          latencies
        end)
      end)
      |> Task.await_many(60_000)
      |> List.flatten()
    end)

  errors = Enum.filter(results, fn {_us, e} -> e != 0 end)
  latencies = results |> Enum.map(&elem(&1, 0)) |> Enum.sort()
  total_ops = length(latencies)
  p50 = Enum.at(latencies, div(total_ops * 50, 100))
  p95 = Enum.at(latencies, div(total_ops * 95, 100))
  p99 = Enum.at(latencies, div(total_ops * 99, 100))
  ops_sec = round(total_ops / (total_us / 1_000_000))
  expected_ctr = workers * div(ops_per_worker, 10)
  {:ok, actual_ctr} = cache.fetch(:load_ctr)

  IO.puts(
    "#{label}: #{total_ops} ops in #{Float.round(total_us / 1000, 1)} ms " <>
      "(#{ops_sec} ops/s) | p50=#{p50}µs p95=#{p95}µs p99=#{p99}µs | " <>
      "errors=#{length(errors)} | counter=#{actual_ctr}/#{expected_ctr}"
  )

  if errors != [] do
    IO.puts("  sample errors: #{inspect(Enum.take(errors, 3))}")
  end
end

IO.puts("\n=== Concurrency Load Tests (60% read, 20% write, 10% has_key?, 10% atomic incr) ===")
run_load.("Postgres (32 workers x 500 ops)", Bench.PostgresCache, 32, 500)
run_load.("SQLite   (16 workers x 300 ops)", Bench.SQLiteCache, 16, 300)

# Cleanup
Ecto.Migrator.down(Bench.PostgresRepo, 9001, Bench.CreateTable, log: false)
File.rm_rf!(sqlite_path)
File.rm_rf!(sqlite_path <> "-wal")
File.rm_rf!(sqlite_path <> "-shm")
