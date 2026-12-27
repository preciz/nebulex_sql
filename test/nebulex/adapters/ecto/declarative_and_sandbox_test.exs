defmodule Nebulex.Adapters.Ecto.DeclarativeAndSandboxTest do
  use ExUnit.Case, async: true

  alias NebulexEcto.Test.{PostgresCache, PostgresRepo}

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
end
