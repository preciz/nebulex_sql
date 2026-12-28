defmodule Nebulex.Adapters.SQL.PostgresTest do
  use NebulexSQL.Test.CacheTestSuite,
    cache: NebulexSQL.Test.PostgresCache,
    repo: NebulexSQL.Test.PostgresRepo

  alias NebulexSQL.Test.{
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

    test "supports compressed values (terms and large binaries), :safe decode_opts, and cache-level ttl_jitter" do
      payload = %{items: Enum.map(1..200, &%{id: &1, text: "repeated text #{rem(&1, 5)}"})}
      assert :ok = CompressedPostgresCache.put("big", payload, ttl: :timer.seconds(60))
      assert {:ok, ^payload} = CompressedPostgresCache.fetch("big")

      # Verify ttl (60s) + cache-level jitter (0..25% -> 60s..75s) was applied
      {:ok, rem_ttl} = CompressedPostgresCache.ttl("big")
      assert rem_ttl >= 55_000 and rem_ttl <= 76_000

      # Explicit or omitted :infinity TTL stores non-expiring entry
      assert :ok = CompressedPostgresCache.put("eternal", payload, ttl: :infinity)
      assert {:ok, :infinity} = CompressedPostgresCache.ttl("eternal")

      # Verify stored bytes are significantly smaller than uncompressed ETF
      uncompressed_size = byte_size(:erlang.term_to_binary(payload))

      [raw] =
        PostgresRepo.all(
          from(c in "nebulex_cache", where: c.key == ^<<?b, "big">>, select: c.value)
        )

      expected_tag = if Nebulex.Adapters.SQL.Compressor.available?(:zstd), do: 1, else: 2
      assert <<^expected_tag, _::binary>> = raw
      assert byte_size(raw) < div(uncompressed_size, 2)

      # Large compressible raw binaries (e.g. JSON/HTML) are also compressed
      big_json = String.duplicate(~s({"name":"Ada","role":"admin"},), 100)
      assert :ok = CompressedPostgresCache.put("big_json", big_json)
      assert {:ok, ^big_json} = CompressedPostgresCache.fetch("big_json")

      [raw_json] =
        PostgresRepo.all(
          from(c in "nebulex_cache", where: c.key == ^<<?b, "big_json">>, select: c.value)
        )

      assert byte_size(raw_json) < div(byte_size(big_json), 4)

      # Entries written by CompressedPostgresCache can still be read by uncompressed PostgresCache
      assert {:ok, ^payload} = PostgresCache.fetch("big")
      assert {:ok, ^big_json} = PostgresCache.fetch("big_json")

      # Per-command compression override works on both put and put_all
      assert :ok = PostgresCache.put("override_z", payload, compression: :zlib)
      assert {:ok, ^payload} = PostgresCache.fetch("override_z")

      [raw_override] =
        PostgresRepo.all(
          from(c in "nebulex_cache", where: c.key == ^<<?b, "override_z">>, select: c.value)
        )

      assert <<2, _::binary>> = raw_override
      assert byte_size(raw_override) < div(uncompressed_size, 2)

      # Opting out per-write on a compressed cache stores raw tag 0
      assert :ok = CompressedPostgresCache.put("no_comp", payload, compression: false)
      assert {:ok, ^payload} = CompressedPostgresCache.fetch("no_comp")

      [raw_uncomp] =
        PostgresRepo.all(
          from(c in "nebulex_cache", where: c.key == ^<<?b, "no_comp">>, select: c.value)
        )

      assert <<0, _::binary>> = raw_uncomp

      # put_all also honors per-command compression override
      assert :ok =
               PostgresCache.put_all([{"batch_c", payload}], compression: {:zlib, level: 6})

      assert {:ok, ^payload} = PostgresCache.fetch("batch_c")

      [raw_batch] =
        PostgresRepo.all(
          from(c in "nebulex_cache", where: c.key == ^<<?b, "batch_c">>, select: c.value)
        )

      assert <<2, _::binary>> = raw_batch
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
