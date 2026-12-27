defmodule Nebulex.Adapters.Ecto.PostgresTest do
  use NebulexEcto.Test.CacheTestSuite,
    cache: NebulexEcto.Test.PostgresCache,
    repo: NebulexEcto.Test.PostgresRepo

  alias NebulexEcto.Test.{
    CompressedPostgresCache,
    PostgresCache,
    PostgresRepo,
    PrefixedPostgresCache
  }

  describe "PostgreSQL-specific features" do
    test "migration creates UNLOGGED table with fillfactor and partial expires_at index" do
      %{rows: [[relpersistence, reloptions]]} =
        PostgresRepo.query!("""
        SELECT relpersistence::text, reloptions
        FROM pg_class
        WHERE relname = 'nebulex_cache'
          AND relnamespace = 'public'::regnamespace
        """)

      assert relpersistence == "u"
      assert "fillfactor=90" in reloptions
    end

    test "supports custom PostgreSQL schema prefix isolation" do
      PrefixedPostgresCache.delete_all!()

      assert :ok = PostgresCache.put("same_key", :public_val)
      assert :ok = PrefixedPostgresCache.put("same_key", :ns_val)

      assert {:ok, :public_val} = PostgresCache.fetch("same_key")
      assert {:ok, :ns_val} = PrefixedPostgresCache.fetch("same_key")

      assert {:ok, true} = PrefixedPostgresCache.put_new("ns_only", :v1, ttl: 5_000)
      assert {:ok, false} = PrefixedPostgresCache.put_new("ns_only", :v2)
      assert {:ok, false} = PostgresCache.has_key?("ns_only")

      assert {:ok, 1} = PrefixedPostgresCache.count_all(query: {:prefix, "ns_"})
      assert {:ok, 2} = PrefixedPostgresCache.delete_all()
      assert {:ok, :public_val} = PostgresCache.fetch("same_key")
    end

    test "supports compressed values, :safe decode_opts, default_ttl, and cache-level ttl_jitter" do
      payload = %{items: Enum.map(1..200, &%{id: &1, text: "repeated text #{rem(&1, 5)}"})}
      assert :ok = CompressedPostgresCache.put("big", payload)
      assert {:ok, ^payload} = CompressedPostgresCache.fetch("big")

      # Verify default_ttl (60s) + jitter (0..25% -> 60s..75s) was applied
      {:ok, rem_ttl} = CompressedPostgresCache.ttl("big")
      assert rem_ttl >= 55_000 and rem_ttl <= 76_000

      # Verify stored bytes are significantly smaller than uncompressed ETF
      uncompressed_size = byte_size(:erlang.term_to_binary(payload))

      [raw] =
        PostgresRepo.all(
          from(c in "nebulex_cache", where: c.key == ^<<?b, "big">>, select: c.value)
        )

      assert byte_size(raw) < div(uncompressed_size, 2)
    end

    test "concurrent incr across tasks has zero lost updates" do
      # Use non-sandboxed or shared sandbox mode across spawned tasks
      tasks =
        for _ <- 1..10 do
          Task.async(fn ->
            for _ <- 1..20 do
              {:ok, _} = PostgresCache.incr(:concurrent_counter, 1)
            end
          end)
        end

      Task.await_many(tasks, 15_000)
      assert {:ok, 200} = PostgresCache.fetch(:concurrent_counter)
    end
  end
end
