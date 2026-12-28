defmodule Nebulex.Adapters.SQL.LifecycleAndOptionsTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Nebulex.Adapters.SQL.{Dialect, GC, Options}
  alias Nebulex.Adapters.SQL.Query, as: CacheQuery
  alias NebulexSQL.Test.{PostgresCache, PostgresRepo, PrefixedPostgresCache, SQLiteRepo}

  defmodule ScratchMigration do
    use Ecto.Migration
    def up, do: Nebulex.Adapters.SQL.Migration.up(table: "scratch_cache_test")
    def down, do: Nebulex.Adapters.SQL.Migration.down(table: "scratch_cache_test")
  end

  defmodule NoPrefixCodec do
    @behaviour Nebulex.Adapters.SQL.Codec

    @impl true
    def encode_key(k, _opts), do: :erlang.term_to_binary(k, [:deterministic])
    @impl true
    def decode_key(b, _opts), do: :erlang.binary_to_term(b)
    @impl true
    def encode_value(v, _opts), do: :erlang.term_to_binary(v)
    @impl true
    def decode_value(b, _opts), do: :erlang.binary_to_term(b)
  end

  defmodule DynamicTestCache do
    use Nebulex.Cache,
      otp_app: :nebulex_sql,
      adapter: Nebulex.Adapters.SQL
  end

  describe "Migration up/down round-trip" do
    setup do
      Ecto.Adapters.SQL.Sandbox.mode(PostgresRepo, :auto)
      Ecto.Adapters.SQL.Sandbox.mode(SQLiteRepo, :auto)

      on_exit(fn ->
        Ecto.Adapters.SQL.Sandbox.mode(PostgresRepo, :manual)
        Ecto.Adapters.SQL.Sandbox.mode(SQLiteRepo, :manual)
      end)

      :ok
    end

    test "creates and drops table cleanly on PostgreSQL and SQLite" do
      Ecto.Migrator.up(PostgresRepo, 9901, ScratchMigration, log: false)

      assert %{rows: [[1]]} =
               PostgresRepo.query!(
                 "SELECT 1 FROM pg_tables WHERE tablename = 'scratch_cache_test'"
               )

      Ecto.Migrator.down(PostgresRepo, 9901, ScratchMigration, log: false)

      assert %{rows: []} =
               PostgresRepo.query!(
                 "SELECT 1 FROM pg_tables WHERE tablename = 'scratch_cache_test'"
               )

      Ecto.Migrator.up(SQLiteRepo, 9901, ScratchMigration, log: false)

      assert %{rows: [["scratch_cache_test"]]} =
               SQLiteRepo.query!(
                 "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'scratch_cache_test'"
               )

      Ecto.Migrator.down(SQLiteRepo, 9901, ScratchMigration, log: false)

      assert %{rows: []} =
               SQLiteRepo.query!(
                 "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'scratch_cache_test'"
               )
    end
  end

  describe "Options and Dialect detection" do
    test "validates start options and jitter bounds" do
      assert {:ok, nil} = Options.validate_jitter(nil)
      assert {:ok, 0.5} = Options.validate_jitter(0.5)
      assert {:ok, +0.0} = Options.validate_jitter(0)
      assert {:error, _} = Options.validate_jitter(-0.1)
      assert {:error, _} = Options.validate_jitter(1.5)
      assert {:error, _} = Options.validate_jitter("0.5")

      assert_raise NimbleOptions.ValidationError, fn ->
        Options.validate_start_opts!([])
      end

      assert_raise NimbleOptions.ValidationError, fn ->
        Options.validate_start_opts!(repo: PostgresRepo, on_busy: :invalid)
      end

      assert_raise NimbleOptions.ValidationError, fn ->
        Options.validate_start_opts!(repo: PostgresRepo, compression: :invalid)
      end

      assert_raise NimbleOptions.ValidationError, fn ->
        Options.validate_start_opts!(
          repo: PostgresRepo,
          codec: {Nebulex.Adapters.SQL.Codec.Default, bad: 1}
        )
      end

      assert_raise NimbleOptions.ValidationError, fn ->
        Options.validate_start_opts!(
          repo: PostgresRepo,
          codec:
            {Nebulex.Adapters.SQL.Codec.Default,
             decode_fun: &:erlang.binary_to_term/1, decode_opts: [:safe]}
        )
      end

      assert_raise NimbleOptions.ValidationError, fn ->
        Options.validate_start_opts!(
          repo: PostgresRepo,
          codec: {Nebulex.Adapters.SQL.Codec.Default, decode_fun: :not_a_fun}
        )
      end

      assert is_binary(Options.start_options_docs())
    end

    test "detects Postgres, SQLite, and Generic dialects and handles MyXQL conflict_target" do
      defmodule FakeMySQLRepo do
        def __adapter__, do: Ecto.Adapters.MyXQL
      end

      assert Dialect.detect(PostgresRepo) == Dialect.Postgres
      assert Dialect.detect(SQLiteRepo) == Dialect.SQLite
      assert Dialect.detect(FakeMySQLRepo) == Dialect.Generic
      assert Dialect.Generic.conflict_target(Ecto.Adapters.MyXQL) == nil
      assert Dialect.Generic.conflict_target(Ecto.Adapters.Postgres) == [:key]
    end
  end

  describe "Background GC, lazy_delete: false, custom codecs, and Query helpers" do
    setup do
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(PostgresRepo)
      Ecto.Adapters.SQL.Sandbox.mode(PostgresRepo, {:shared, self()})
      PostgresCache.delete_all!()
      PrefixedPostgresCache.delete_all!()
      :ok
    end

    test "automatic gc_interval timer sweeps expired entries and enforces max_size" do
      pid =
        start_supervised!(
          {DynamicTestCache,
           name: nil,
           repo: PostgresRepo,
           table: "nebulex_cache",
           gc_interval: 30,
           max_size: 2,
           repo_opts: [log: false]}
        )

      DynamicTestCache.put_dynamic_cache(pid)

      assert :ok = DynamicTestCache.put(:exp, 1, ttl: 10)
      assert :ok = DynamicTestCache.put(:k1, 1)
      Process.sleep(5)
      assert :ok = DynamicTestCache.put(:k2, 2)
      Process.sleep(5)
      assert :ok = DynamicTestCache.put(:k3, 3)

      # Wait for background GC timer tick
      Process.sleep(90)

      assert {:ok, false} = DynamicTestCache.has_key?(:exp)
      assert {:ok, 2} = DynamicTestCache.count_all()
      assert {:ok, false} = DynamicTestCache.has_key?(:k1)
      assert {:ok, true} = DynamicTestCache.has_key?(:k2)
      assert {:ok, true} = DynamicTestCache.has_key?(:k3)
    end

    test "GC.sweep with max_size respects PostgreSQL schema prefix" do
      assert :ok = PrefixedPostgresCache.put(:p1, 1)
      Process.sleep(5)
      assert :ok = PrefixedPostgresCache.put(:p2, 2)
      Process.sleep(5)
      assert :ok = PrefixedPostgresCache.put(:p3, 3)

      meta = Nebulex.Adapter.lookup_meta(PrefixedPostgresCache)
      assert %{expired: 0, evicted: 1} = GC.sweep(%{meta | max_size: 2})
      assert {:ok, 2} = PrefixedPostgresCache.count_all()
    end

    test "lazy_delete: false leaves expired rows in DB until GC sweeps them" do
      pid =
        start_supervised!(
          {DynamicTestCache,
           name: nil,
           repo: PostgresRepo,
           table: "nebulex_cache",
           lazy_delete: false,
           repo_opts: [log: false]}
        )

      DynamicTestCache.put_dynamic_cache(pid)
      assert :ok = DynamicTestCache.put(:ld, :val, ttl: 15)
      Process.sleep(35)

      assert {:error, %Nebulex.KeyError{reason: :expired}} = DynamicTestCache.fetch(:ld)
      # Still :expired (not :not_found) because lazy_delete is false
      assert {:error, %Nebulex.KeyError{reason: :expired}} = DynamicTestCache.ttl(:ld)
      assert {:ok, 1} = DynamicTestCache.count_all(query: :expired)

      assert {:ok, %{expired: 1, evicted: 0}} = GC.run(pid)
      assert {:error, %Nebulex.KeyError{reason: :not_found}} = DynamicTestCache.fetch(:ld)
    end

    test "custom codec composes with compression and raises QueryError on prefix query without prefix_bounds" do
      pid =
        start_supervised!(
          {DynamicTestCache,
           name: nil,
           repo: PostgresRepo,
           table: "nebulex_cache",
           codec: NoPrefixCodec,
           compression: :zlib,
           repo_opts: [log: false]}
        )

      DynamicTestCache.put_dynamic_cache(pid)
      assert :ok = DynamicTestCache.put("a/1", 100)
      assert {:ok, 100} = DynamicTestCache.fetch("a/1")

      big = String.duplicate("custom codec compressed payload ", 50)
      assert :ok = DynamicTestCache.put("a/big", big)
      assert {:ok, ^big} = DynamicTestCache.fetch("a/big")

      assert {:ok, %{compression: Nebulex.Adapters.SQL.Compressor.Zlib}} =
               DynamicTestCache.info(:storage)

      assert_raise Nebulex.QueryError, ~r/does not implement prefix_bounds/, fn ->
        DynamicTestCache.get_all(query: {:prefix, "a/"})
      end
    end

    test "Codec.Default supports custom :decode_fun end-to-end" do
      parent = self()

      decode_fun = fn bin ->
        send(parent, :custom_decode_called)
        :erlang.binary_to_term(bin, [:safe])
      end

      pid =
        start_supervised!(
          {DynamicTestCache,
           name: nil,
           repo: PostgresRepo,
           table: "nebulex_cache",
           codec: {Nebulex.Adapters.SQL.Codec.Default, decode_fun: decode_fun},
           repo_opts: [log: false]}
        )

      DynamicTestCache.put_dynamic_cache(pid)

      assert :ok = DynamicTestCache.put({:term_key, 1}, %{hello: :world})
      assert {:ok, %{hello: :world}} = DynamicTestCache.fetch({:term_key, 1})
      assert_received :custom_decode_called

      # Raw binary key and raw binary value bypass :decode_fun
      assert :ok = DynamicTestCache.put("bin/key", "raw-bytes")
      assert {:ok, "raw-bytes"} = DynamicTestCache.fetch("bin/key")
      refute_received :custom_decode_called

      # Prefix scan still works with :decode_fun
      assert {:ok, [{"bin/key", "raw-bytes"}]} =
               DynamicTestCache.get_all(query: {:prefix, "bin/"})

      refute_received :custom_decode_called
    end

    test "Query helpers (expired, prefix with opts, offset streaming without limit)" do
      assert :ok =
               PostgresCache.put_all([
                 {"q/1", 1},
                 {"q/2", 2},
                 {"q/3", 3},
                 {"q/4", 4},
                 {"q/5", 5}
               ])

      assert :ok = PostgresCache.put("q/exp", 0, ttl: 10)
      Process.sleep(25)

      exp_q =
        PostgresCache
        |> CacheQuery.base()
        |> CacheQuery.expired()
        |> CacheQuery.prefix("q/", [])

      assert {:ok, [{"q/exp", 0}]} = PostgresCache.get_all(query: exp_q)

      # Custom ordered query WITHOUT limit exercises offset_stream across multiple pages
      ordered_q =
        PostgresCache
        |> CacheQuery.base()
        |> CacheQuery.alive()
        |> CacheQuery.prefix("q/", PostgresCache)
        |> order_by([c], desc: c.key)

      {:ok, stream} = PostgresCache.stream([query: ordered_q, select: :value], max_entries: 2)
      assert Enum.to_list(stream) == [5, 4, 3, 2, 1]

      # Existing literal and pinned offset (without limit) are preserved across stream pages
      lit_offset_q =
        PostgresCache
        |> CacheQuery.base()
        |> CacheQuery.alive()
        |> CacheQuery.prefix("q/", PostgresCache)
        |> order_by([c], asc: c.key)
        |> offset(2)

      {:ok, lit_stream} =
        PostgresCache.stream([query: lit_offset_q, select: :value], max_entries: 2)

      assert Enum.to_list(lit_stream) == [3, 4, 5]

      skip = 2

      pin_offset_q =
        PostgresCache
        |> CacheQuery.base()
        |> CacheQuery.alive()
        |> CacheQuery.prefix("q/", PostgresCache)
        |> order_by([c], asc: c.key)
        |> offset(^skip)

      {:ok, pin_stream} =
        PostgresCache.stream([query: pin_offset_q, select: :value], max_entries: 2)

      assert Enum.to_list(pin_stream) == [3, 4, 5]

      # Custom %Ecto.Query{} with a :select clause raises Nebulex.QueryError
      select_q =
        PostgresCache
        |> CacheQuery.base()
        |> select([c], c.key)

      assert_raise Nebulex.QueryError, ~r/must not include a :select clause/, fn ->
        PostgresCache.get_all(query: select_q)
      end

      assert_raise Nebulex.QueryError, ~r/must not include a :select clause/, fn ->
        PostgresCache.stream(query: select_q)
      end
    end
  end
end
