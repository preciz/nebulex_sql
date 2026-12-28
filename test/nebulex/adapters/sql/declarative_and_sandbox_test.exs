defmodule Nebulex.Adapters.SQL.DeclarativeAndSandboxTest do
  use ExUnit.Case, async: true

  alias NebulexSQL.Test.{PostgresCache, PostgresRepo}

  defmodule CachedService do
    use Nebulex.Caching, cache: PostgresCache

    @decorate cacheable(key: {:expensive, x}, opts: [ttl: 60_000])
    def compute(x, counter) do
      Agent.get_and_update(counter, fn n -> {x * 10 + n, n + 1} end)
    end

    @decorate cache_evict(key: {:expensive, x})
    def invalidate(x), do: x

    @decorate cache_put(key: {:expensive, x}, opts: [ttl: 60_000])
    def refresh(x, val) do
      _ = x
      val
    end
  end

  defmodule GeneratedKeyService do
    use Nebulex.Caching,
      cache: PostgresCache,
      default_key_generator: &Nebulex.Adapters.SQL.generate_key/1

    @decorate cacheable(opts: [ttl: 60_000])
    def first_fn(arg, _counter) do
      {:first, arg}
    end

    @decorate cacheable(opts: [ttl: 60_000])
    def second_fn(arg, _counter) do
      {:second, arg}
    end

    @decorate cacheable(opts: [ttl: 60_000])
    def overloaded(x, _counter) do
      {:arity_2, x}
    end

    @decorate cacheable(opts: [ttl: 60_000])
    def overloaded(x, _ignored, _counter) do
      {:arity_3, x}
    end

    @decorate cacheable(opts: [ttl: 60_000])
    def large_arg(payload, counter) do
      calls = Agent.get_and_update(counter, fn n -> {n, n + 1} end)
      {byte_size_or_count(payload), calls}
    end

    @decorate cacheable(opts: [ttl: 60_000])
    def map_arg(map, counter) do
      calls = Agent.get_and_update(counter, fn n -> {n, n + 1} end)
      {map, calls}
    end

    defp byte_size_or_count(bin) when is_binary(bin), do: byte_size(bin)
    defp byte_size_or_count(map) when is_map(map), do: map_size(map)
  end

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(PostgresRepo)
    :ok
  end

  test "Nebulex.Caching decorators work seamlessly with Ecto adapter inside async SQL Sandbox" do
    {:ok, counter} = Agent.start_link(fn -> 1 end)

    assert 51 == CachedService.compute(5, counter)
    # Second call hits Postgres cache
    assert 51 == CachedService.compute(5, counter)
    assert 2 == Agent.get(counter, & &1)

    assert 999 == CachedService.refresh(5, 999)
    assert 999 == CachedService.compute(5, counter)

    assert 5 == CachedService.invalidate(5)
    assert 52 == CachedService.compute(5, counter)
  end

  test "async sandbox isolates cache writes between tests" do
    assert :ok = PostgresCache.put(:sandbox_only_key, :isolated)
    assert {:ok, :isolated} = PostgresCache.fetch(:sandbox_only_key)
  end

  describe "Nebulex.Adapters.SQL.generate_key/1" do
    test "avoids cross-function and cross-arity collisions with identical arguments" do
      {:ok, counter} = Agent.start_link(fn -> 1 end)

      assert {:first, :same} == GeneratedKeyService.first_fn(:same, counter)
      assert {:second, :same} == GeneratedKeyService.second_fn(:same, counter)
      assert {:first, :same} == GeneratedKeyService.first_fn(:same, counter)

      assert {:arity_2, :same} == GeneratedKeyService.overloaded(:same, counter)
      assert {:arity_3, :same} == GeneratedKeyService.overloaded(:same, :extra, counter)
      assert {:arity_2, :same} == GeneratedKeyService.overloaded(:same, counter)
    end

    test "handles >10 KB binary and map arguments on PostgreSQL without hitting B-tree key limit" do
      {:ok, counter} = Agent.start_link(fn -> 1 end)
      big_bin = String.duplicate("prompt-data-", 1_000)
      assert byte_size(big_bin) > 10_000

      big_map = Map.new(1..400, fn i -> {"field_#{i}", String.duplicate("v", 30)} end)
      assert byte_size(:erlang.term_to_binary(big_map)) > 10_000

      assert {12_000, 1} == GeneratedKeyService.large_arg(big_bin, counter)
      assert {12_000, 1} == GeneratedKeyService.large_arg(big_bin, counter)

      assert {400, 2} == GeneratedKeyService.large_arg(big_map, counter)
      assert {400, 2} == GeneratedKeyService.large_arg(big_map, counter)
      assert 3 == Agent.get(counter, & &1)
    end

    test "is deterministic for maps regardless of key insertion order" do
      {:ok, counter} = Agent.start_link(fn -> 1 end)
      m1 = Map.new([{:z, 1}, {:a, 2}, {:m, 3}])
      m2 = Map.new([{:a, 2}, {:m, 3}, {:z, 1}])

      assert {m1, 1} == GeneratedKeyService.map_arg(m1, counter)
      assert {m1, 1} == GeneratedKeyService.map_arg(m2, counter)
      assert 2 == Agent.get(counter, & &1)

      ctx1 = %{module: MyMod, function_name: :fetch, arity: 1, args: [m1]}
      ctx2 = %{module: MyMod, function_name: :fetch, arity: 1, args: [m2]}
      assert Nebulex.Adapters.SQL.generate_key(ctx1) == Nebulex.Adapters.SQL.generate_key(ctx2)
    end

    test "supports index-accelerated prefix eviction by function or module" do
      {:ok, counter} = Agent.start_link(fn -> 1 end)

      assert {:first, :a} == GeneratedKeyService.first_fn(:a, counter)
      assert {:first, :b} == GeneratedKeyService.first_fn(:b, counter)
      assert {:second, :a} == GeneratedKeyService.second_fn(:a, counter)

      fn_prefix = "#{inspect(GeneratedKeyService)}/first_fn/"
      mod_prefix = "#{inspect(GeneratedKeyService)}/"

      assert {:ok, 2} == PostgresCache.count_all(query: {:prefix, fn_prefix})
      assert {:ok, 3} == PostgresCache.count_all(query: {:prefix, mod_prefix})

      assert {:ok, 2} == PostgresCache.delete_all(query: {:prefix, fn_prefix})
      assert {:ok, 0} == PostgresCache.count_all(query: {:prefix, fn_prefix})
      assert {:ok, 1} == PostgresCache.count_all(query: {:prefix, mod_prefix})

      assert {:ok, 1} == PostgresCache.delete_all(query: {:prefix, mod_prefix})
      assert {:ok, 0} == PostgresCache.count_all(query: {:prefix, mod_prefix})
    end
  end
end
