defmodule NebulexEcto.Test.CacheTestSuite do
  @moduledoc """
  Shared Nebulex 3.1 contract test suite executed against Postgres, SQLite,
  and Generic dialects.
  """

  defmacro __using__(opts) do
    cache = Keyword.fetch!(opts, :cache)
    repo = Keyword.fetch!(opts, :repo)

    quote do
      use ExUnit.Case, async: false

      import Ecto.Query

      alias Nebulex.Adapters.Ecto.{Entry, GC}
      alias Nebulex.Adapters.Ecto.Query, as: CacheQuery

      @cache unquote(cache)
      @repo unquote(repo)

      setup do
        :ok = Ecto.Adapters.SQL.Sandbox.checkout(@repo)
        Ecto.Adapters.SQL.Sandbox.mode(@repo, {:shared, self()})
        @cache.delete_all!()
        :ok
      end

      describe "KV basic operations" do
        test "put, fetch, get, has_key?, delete" do
          assert {:error, %Nebulex.KeyError{key: :missing, reason: :not_found}} =
                   @cache.fetch(:missing)

          assert {:ok, nil} = @cache.get(:missing)
          assert {:ok, :fallback} = @cache.get(:missing, :fallback)
          assert {:ok, false} = @cache.has_key?(:missing)

          assert :ok = @cache.put(:k1, "hello")
          assert {:ok, "hello"} = @cache.fetch(:k1)
          assert {:ok, "hello"} = @cache.get(:k1)
          assert {:ok, true} = @cache.has_key?(:k1)

          assert :ok = @cache.put(:k1, "updated")
          assert {:ok, "updated"} = @cache.fetch(:k1)

          assert :ok = @cache.delete(:k1)
          assert {:ok, false} = @cache.has_key?(:k1)
          assert :ok = @cache.delete(:never_existed)
        end

        test "supports arbitrary Elixir keys and values including falsy, binary, maps" do
          cases = [
            {"string/key", "raw binary"},
            {"empty_bin", ""},
            {<<0, 1, 255, 254>>, <<255, 0, 128, 1>>},
            {:nil_val, nil},
            {:false_val, false},
            {:true_val, true},
            {:zero_val, 0},
            {{:tuple, 1, "a"}, %{nested: [1, 2, {:ok, true}]}},
            {%{b: 2, a: 1}, "canonical map key"}
          ]

          for {k, v} <- cases do
            assert :ok = @cache.put(k, v)
            assert {:ok, ^v} = @cache.fetch(k)
          end

          # Map with different key construction order must hit the same cache entry
          assert {:ok, "canonical map key"} = @cache.fetch(%{a: 1, b: 2})
        end

        test "put_new inserts when missing or expired, fails when alive" do
          assert {:ok, true} = @cache.put_new(:pn1, :v1)
          assert {:ok, false} = @cache.put_new(:pn1, :v2)
          assert {:ok, :v1} = @cache.fetch(:pn1)

          # Expired entry must be treated as absent by put_new
          assert :ok = @cache.put(:pn_exp, :old, ttl: 20)
          Process.sleep(40)
          assert {:ok, true} = @cache.put_new(:pn_exp, :new, ttl: 5_000)
          assert {:ok, :new} = @cache.fetch(:pn_exp)
        end

        test "put with keep_ttl: true retains TTL for alive key and sets new TTL for expired/missing" do
          assert :ok = @cache.put(:kt1, :v1, ttl: 5_000)
          {:ok, ttl_before} = @cache.ttl(:kt1)
          assert ttl_before > 3_000 and ttl_before <= 5_000

          assert :ok = @cache.put(:kt1, :v2, ttl: 60_000, keep_ttl: true)
          assert {:ok, :v2} = @cache.fetch(:kt1)
          {:ok, ttl_after} = @cache.ttl(:kt1)
          assert ttl_after <= 5_000

          # Missing key with keep_ttl: true gets the supplied TTL
          assert :ok = @cache.put(:kt_missing, :v1, ttl: 5_000, keep_ttl: true)
          {:ok, ttl_m} = @cache.ttl(:kt_missing)
          assert ttl_m > 3_000 and ttl_m <= 5_000

          # Expired key with keep_ttl: true gets the supplied TTL
          assert :ok = @cache.put(:kt_exp, :old, ttl: 15)
          Process.sleep(35)
          assert :ok = @cache.put(:kt_exp, :fresh, ttl: 5_000, keep_ttl: true)
          assert {:ok, :fresh} = @cache.fetch(:kt_exp)
          {:ok, ttl_e} = @cache.ttl(:kt_exp)
          assert ttl_e > 3_000 and ttl_e <= 5_000
        end

        test "replace updates only existing alive keys and respects keep_ttl" do
          assert {:ok, false} = @cache.replace(:missing, :v1)

          assert :ok = @cache.put(:rep1, :v1, ttl: 5_000)
          # replace defaults to keep_ttl: true in Nebulex
          assert {:ok, true} = @cache.replace(:rep1, :v2, ttl: 60_000)
          assert {:ok, :v2} = @cache.fetch(:rep1)
          {:ok, ttl_kept} = @cache.ttl(:rep1)
          assert ttl_kept <= 5_000

          # replace with keep_ttl: false overwrites TTL
          assert {:ok, true} = @cache.replace(:rep1, :v3, ttl: 60_000, keep_ttl: false)
          {:ok, ttl_new} = @cache.ttl(:rep1)
          assert ttl_new > 50_000

          # replace on expired key returns false
          assert :ok = @cache.put(:rep_exp, :old, ttl: 15)
          Process.sleep(35)
          assert {:ok, false} = @cache.replace(:rep_exp, :new)
        end

        test "take removes and returns value or KeyError (:not_found / :expired)" do
          assert {:error, %Nebulex.KeyError{key: :none, reason: :not_found}} = @cache.take(:none)

          assert :ok = @cache.put(:t1, {:data, 42})
          assert {:ok, {:data, 42}} = @cache.take(:t1)
          assert {:ok, false} = @cache.has_key?(:t1)
          assert {:error, %Nebulex.KeyError{key: :t1, reason: :not_found}} = @cache.take(:t1)

          assert :ok = @cache.put(:t_exp, :stale, ttl: 15)
          Process.sleep(35)
          assert {:error, %Nebulex.KeyError{key: :t_exp, reason: :expired}} = @cache.take(:t_exp)
        end

        test "put_all and put_new_all handle batches, duplicates, and expired entries" do
          assert :ok = @cache.put_all([])
          assert :ok = @cache.put_all(%{})

          # Duplicate key in list -> last value wins
          assert :ok = @cache.put_all(a: 1, b: 2, a: 3)
          assert {:ok, 3} = @cache.fetch(:a)
          assert {:ok, 2} = @cache.fetch(:b)

          # put_new_all fails atomically if any key is alive
          assert {:ok, false} = @cache.put_new_all(b: 20, c: 30)
          assert {:ok, 2} = @cache.fetch(:b)
          assert {:ok, false} = @cache.has_key?(:c)

          # put_new_all succeeds when all keys are missing or expired
          assert :ok = @cache.put(:d, :old, ttl: 15)
          Process.sleep(35)
          assert {:ok, true} = @cache.put_new_all(c: 30, d: :new)
          assert {:ok, 30} = @cache.fetch(:c)
          assert {:ok, :new} = @cache.fetch(:d)
        end

        test "put_all chunks large batches cleanly" do
          entries = for i <- 1..600, do: {"batch/#{i}", i}
          assert :ok = @cache.put_all(entries)
          assert {:ok, 600} = @cache.count_all()
          assert {:ok, 1} = @cache.fetch("batch/1")
          assert {:ok, 600} = @cache.fetch("batch/600")
        end
      end

      describe "TTL, expire, touch, and jitter" do
        test "ttl, expire, touch, and expiration semantics" do
          assert {:error, %Nebulex.KeyError{reason: :not_found}} = @cache.ttl(:nope)
          assert {:ok, false} = @cache.expire(:nope, 1_000)
          assert {:ok, false} = @cache.touch(:nope)

          assert :ok = @cache.put(:inf, :v)
          assert {:ok, :infinity} = @cache.ttl(:inf)
          assert {:ok, true} = @cache.touch(:inf)

          assert {:ok, true} = @cache.expire(:inf, 5_000)
          {:ok, rem_ttl} = @cache.ttl(:inf)
          assert is_integer(rem_ttl) and rem_ttl > 3_000 and rem_ttl <= 5_000

          assert {:ok, true} = @cache.expire(:inf, :infinity)
          assert {:ok, :infinity} = @cache.ttl(:inf)

          # ttl: 0 expires immediately
          assert :ok = @cache.put(:zero, :v, ttl: 0)
          assert {:error, %Nebulex.KeyError{reason: :expired}} = @cache.fetch(:zero)
          assert {:ok, false} = @cache.has_key?(:zero)

          # Expiration on fetch triggers lazy delete
          assert :ok = @cache.put(:short, :v, ttl: 20)
          Process.sleep(40)
          assert {:error, %Nebulex.KeyError{reason: :expired}} = @cache.fetch(:short)
          # Second fetch sees :not_found because lazy delete reaped it
          assert {:error, %Nebulex.KeyError{reason: :not_found}} = @cache.fetch(:short)
        end

        test "per-command ttl_jitter extends finite TTL within expected range" do
          assert :ok = @cache.put(:jit, :v, ttl: 1_000, ttl_jitter: 0.5)
          {:ok, rem_ttl} = @cache.ttl(:jit)
          assert rem_ttl >= 800 and rem_ttl <= 1_550
        end
      end

      describe "counters (incr / decr)" do
        test "incr and decr initialize, increment, preserve TTL, reset expired, and reject non-integers" do
          assert {:ok, 1} = @cache.incr(:c1)
          assert {:ok, 6} = @cache.incr(:c1, 5)
          assert {:ok, 4} = @cache.decr(:c1, 2)
          assert {:ok, 4} = @cache.incr(:c1, 0)

          # Initial with default & TTL; subsequent increments preserve TTL
          assert {:ok, 15} = @cache.incr(:c2, 5, default: 10, ttl: 5_000)
          {:ok, ttl1} = @cache.ttl(:c2)
          assert ttl1 > 3_000 and ttl1 <= 5_000

          assert {:ok, 20} = @cache.incr(:c2, 5, ttl: 60_000)
          {:ok, ttl2} = @cache.ttl(:c2)
          assert ttl2 <= 5_000

          # Expired counter resets to default + amount with new TTL
          assert {:ok, 10} = @cache.incr(:c_exp, 10, ttl: 15)
          Process.sleep(35)
          assert {:ok, 3} = @cache.incr(:c_exp, 3, default: 0, ttl: 5_000)
          assert {:ok, 3} = @cache.fetch(:c_exp)

          # Non-integer value returns Nebulex.Error
          assert :ok = @cache.put(:not_int, "abc")

          assert {:error, %Nebulex.Error{reason: {:invalid_counter_value, "abc"}}} =
                   @cache.incr(:not_int)
        end
      end

      describe "CompositeKV operations" do
        test "get_and_update, update, fetch_or_store, get_or_store" do
          assert {:ok, {nil, 1}} = @cache.get_and_update(:g1, fn v -> {v, (v || 0) + 1} end)
          assert {:ok, {1, 2}} = @cache.get_and_update(:g1, fn v -> {v, v + 1} end)
          assert {:ok, {2, nil}} = @cache.get_and_update(:g1, fn _ -> :pop end)
          assert {:ok, false} = @cache.has_key?(:g1)

          assert {:ok, [1]} = @cache.update(:u1, [1], fn list -> [2 | list] end)
          assert {:ok, [2, 1]} = @cache.update(:u1, [1], fn list -> [2 | list] end)

          assert {:ok, "computed"} = @cache.fetch_or_store(:fos, fn -> {:ok, "computed"} end)
          assert {:ok, "computed"} = @cache.fetch_or_store(:fos, fn -> {:ok, "other"} end)

          assert {:error, %Nebulex.Error{reason: :boom}} =
                   @cache.fetch_or_store(:fos_err, fn -> {:error, :boom} end)

          assert {:ok, false} = @cache.has_key?(:fos_err)

          assert {:ok, :stored} = @cache.get_or_store(:gos, fn -> :stored end)
          assert {:ok, :stored} = @cache.get_or_store(:gos, fn -> :ignored end)
        end
      end

      describe "Queryable API (get_all, count_all, delete_all, stream)" do
        test "shared {:in, keys} and query: nil with all select options" do
          assert :ok = @cache.put_all(a: 1, b: 2, c: 3)
          assert :ok = @cache.put(:exp, 99, ttl: 15)
          Process.sleep(35)

          assert {:ok, []} = @cache.get_all(in: [])
          assert {:ok, 0} = @cache.count_all(in: [])
          assert {:ok, 0} = @cache.delete_all(in: [])

          {:ok, pairs} = @cache.get_all(in: [:a, :b, :exp, :missing, :a])
          assert Enum.sort(pairs) == [a: 1, b: 2]

          {:ok, keys} = @cache.get_all(in: [:a, :c], select: :key)
          assert Enum.sort(keys) == [:a, :c]

          {:ok, vals} = @cache.get_all(in: [:a, :c], select: :value)
          assert Enum.sort(vals) == [1, 3]

          {:ok, entries} = @cache.get_all(in: [:a], select: :entry)
          assert [%Entry{key: :a, value: 1, expires_at: nil, touched_at: touched}] = entries
          assert is_integer(touched)

          assert {:ok, 2} = @cache.count_all(in: [:a, :b, :exp, :missing])
          assert {:ok, 3} = @cache.count_all()

          # Expired query
          assert {:ok, 1} = @cache.count_all(query: :expired)
          assert {:ok, [exp: 99]} = @cache.get_all(query: :expired)
          assert {:ok, 1} = @cache.delete_all(query: :expired)
          assert {:ok, 0} = @cache.count_all(query: :expired)

          # Delete {:in, keys}
          assert {:ok, 2} = @cache.delete_all(in: [:a, :b, :missing])
          assert {:ok, [c: 3]} = @cache.get_all()

          # Invalid query raises Nebulex.QueryError per Nebulex 3.1 contract
          assert_raise Nebulex.QueryError, fn ->
            @cache.get_all(query: :invalid_q)
          end
        end

        test "prefix queries including empty prefix, 0xFF bytes, and SQL LIKE wildcards" do
          assert :ok =
                   @cache.put_all([
                     {"user/1", :u1},
                     {"user/2", :u2},
                     {"user_other/1", :other},
                     {"audio/100%/a_b\\c", :wildcard},
                     {"audio/100X/nope", :not_wildcard},
                     {<<"hi", 255, "a">>, :ff_hit},
                     {<<"hi", 255, 255>>, :ff_hit2},
                     {<<"hj">>, :ff_miss},
                     {:atom_key, :not_binary}
                   ])

          {:ok, users} = @cache.get_all(query: {:prefix, "user/"})
          assert Enum.sort(users) == [{"user/1", :u1}, {"user/2", :u2}]
          assert {:ok, 2} = @cache.count_all(query: {:prefix, "user/"})

          # SQL LIKE wildcards % _ \ must be matched literally, not as wildcards
          {:ok, wild} = @cache.get_all(query: {:prefix, "audio/100%/a_b\\"})
          assert wild == [{"audio/100%/a_b\\c", :wildcard}]

          # 0xFF trailing bytes in prefix
          {:ok, ff} = @cache.get_all(query: {:prefix, <<"hi", 255>>})
          assert Enum.sort(ff) == [{<<"hi", 255, "a">>, :ff_hit}, {<<"hi", 255, 255>>, :ff_hit2}]

          # Empty prefix matches all binary keys and excludes non-binary term keys
          {:ok, all_bin_keys} = @cache.get_all(query: {:prefix, ""}, select: :key)
          assert length(all_bin_keys) == 8
          refute :atom_key in all_bin_keys

          # Prefix delete
          assert {:ok, 2} = @cache.delete_all(query: {:prefix, "user/"})
          assert {:ok, 0} = @cache.count_all(query: {:prefix, "user/"})
          assert {:ok, :other} = @cache.fetch("user_other/1")
        end

        test "composable custom %Ecto.Query{} via Nebulex.Adapters.Ecto.Query" do
          assert :ok =
                   @cache.put_all([
                     {"hist/001", %{seq: 1}},
                     {"hist/002", %{seq: 2}},
                     {"hist/003", %{seq: 3}},
                     {"other/1", %{seq: 99}}
                   ])

          assert :ok = @cache.put("hist/004", %{seq: 4}, ttl: 15)
          Process.sleep(35)

          query =
            @cache
            |> CacheQuery.base()
            |> CacheQuery.alive()
            |> CacheQuery.prefix("hist/")
            |> order_by([c], desc: c.key)
            |> limit(2)

          assert {:ok, [%{seq: 3}, %{seq: 2}]} = @cache.get_all(query: query, select: :value)

          {:ok, stream} = @cache.stream(query: query, select: :value)
          assert Enum.to_list(stream) == [%{seq: 3}, %{seq: 2}]
        end

        test "keyset-paginated and {:in, keys} streaming across multiple pages" do
          entries = for i <- 1..25, do: {"s/#{String.pad_leading("#{i}", 3, "0")}", i}
          assert :ok = @cache.put_all(entries)

          {:ok, stream} = @cache.stream([], max_entries: 4)
          assert stream |> Enum.to_list() |> Enum.sort() == entries

          {:ok, val_stream} = @cache.stream([select: :value], max_entries: 4)
          assert val_stream |> Enum.to_list() |> Enum.sort() == Enum.to_list(1..25)

          {:ok, key_stream} = @cache.stream([select: :key], max_entries: 4)
          assert key_stream |> Enum.to_list() |> length() == 25

          {:ok, entry_stream} = @cache.stream([select: :entry], max_entries: 5)
          collected = Enum.to_list(entry_stream)
          assert length(collected) == 25
          assert Enum.all?(collected, &match?(%Entry{}, &1))

          # {:in, keys} stream
          {:ok, in_stream} =
            @cache.stream([in: ["s/001", "s/005", "s/025", "missing"], select: :value],
              max_entries: 2
            )

          assert in_stream |> Enum.to_list() |> Enum.sort() == [1, 5, 25]

          # Prefix stream
          {:ok, p_stream} =
            @cache.stream([query: {:prefix, "s/02"}, select: :value], max_entries: 2)

          assert p_stream |> Enum.to_list() |> Enum.sort() == [20, 21, 22, 23, 24, 25]
        end
      end

      describe "Transactions" do
        test "transaction commits, reports in_transaction?, rolls back, and bubbles exceptions" do
          assert {:ok, false} = @cache.in_transaction?()

          assert {:ok, :done} =
                   @cache.transaction(fn ->
                     assert {:ok, true} = @cache.in_transaction?()
                     :ok = @cache.put(:tx1, :val)
                     :done
                   end)

          assert {:ok, :val} = @cache.fetch(:tx1)
          assert {:ok, false} = @cache.in_transaction?()

          assert {:error, %Nebulex.Error{reason: :abort_me}} =
                   @cache.transaction(fn ->
                     :ok = @cache.put(:tx2, :rolled_back)
                     @repo.rollback(:abort_me)
                   end)

          assert {:ok, false} = @cache.has_key?(:tx2)

          assert_raise RuntimeError, "tx boom", fn ->
            @cache.transaction(fn ->
              :ok = @cache.put(:tx3, :rolled_back)
              raise "tx boom"
            end)
          end

          assert {:ok, false} = @cache.has_key?(:tx3)
        end
      end

      describe "Info, Stats, Observable, and GC" do
        test "info returns server, stats, and storage metadata" do
          assert {:ok, all} = @cache.info()
          assert all.server.cache_module == @cache
          assert all.storage.repo == @repo
          assert is_map(all.stats)

          assert {:ok, %{storage: %{repo: @repo}, server: %{cache_module: @cache}}} =
                   @cache.info([:storage, :server])

          assert {:ok, %{repo: @repo}} = @cache.info(:storage)
        end

        test "observable event listeners receive cache entry events" do
          parent = self()
          listener = fn event -> send(parent, {:cache_event, event}) end

          assert :ok = @cache.register_event_listener(listener, id: :test_listener)
          on_exit(fn -> @cache.unregister_event_listener(:test_listener) end)

          assert :ok = @cache.put(:obs1, :v1)
          assert_receive {:cache_event, %{target: {:key, :obs1}, type: :inserted}}

          assert :ok = @cache.delete(:obs1)
          assert_receive {:cache_event, %{target: {:key, :obs1}, type: :deleted}}
        end

        test "GC.run sweeps expired rows and enforces max_size by touched_at" do
          assert :ok = @cache.put(:gc_exp, :v, ttl: 15)
          assert :ok = @cache.put(:gc_live, :v, ttl: 60_000)
          Process.sleep(35)

          assert {:ok, %{expired: 1, evicted: 0}} = GC.run(@cache)
          assert {:ok, false} = @cache.has_key?(:gc_exp)
          assert {:ok, :v} = @cache.fetch(:gc_live)

          # Test max_size eviction keeping most recently touched keys
          @cache.delete_all!()
          assert :ok = @cache.put(:k1, 1)
          Process.sleep(5)
          assert :ok = @cache.put(:k2, 2)
          Process.sleep(5)
          assert :ok = @cache.put(:k3, 3)
          Process.sleep(5)
          # Touch :k1 so :k2 becomes oldest!
          assert {:ok, true} = @cache.touch(:k1)

          meta = Nebulex.Adapter.lookup_meta(@cache)
          assert %{expired: 0, evicted: 1} = GC.sweep(%{meta | max_size: 2})

          assert {:ok, true} = @cache.has_key?(:k1)
          assert {:ok, false} = @cache.has_key?(:k2)
          assert {:ok, true} = @cache.has_key?(:k3)
        end
      end
    end
  end
end
