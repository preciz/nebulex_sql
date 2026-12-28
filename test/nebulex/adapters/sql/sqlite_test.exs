defmodule Nebulex.Adapters.SQL.SQLiteTest do
  use NebulexSQL.Test.CacheTestSuite,
    cache: NebulexSQL.Test.SQLiteCache,
    repo: NebulexSQL.Test.SQLiteRepo

  defmodule FlakyBusyDialect do
    @behaviour Nebulex.Adapters.SQL.Dialect

    @impl true
    defdelegate supports_returning?, to: Nebulex.Adapters.SQL.Dialect.SQLite
    @impl true
    defdelegate supports_conditional_upsert?, to: Nebulex.Adapters.SQL.Dialect.SQLite
    @impl true
    defdelegate conflict_target(adapter), to: Nebulex.Adapters.SQL.Dialect.SQLite
    @impl true
    defdelegate write_transaction_opts, to: Nebulex.Adapters.SQL.Dialect.SQLite
    @impl true
    defdelegate default_batch_size, to: Nebulex.Adapters.SQL.Dialect.SQLite
    @impl true
    defdelegate default_busy_retries, to: Nebulex.Adapters.SQL.Dialect.SQLite
    @impl true
    defdelegate lock_for_update(q), to: Nebulex.Adapters.SQL.Dialect.SQLite
    @impl true
    defdelegate delete_overflow(r, s, m, o), to: Nebulex.Adapters.SQL.Dialect.SQLite

    @impl true
    def retryable_error?(%RuntimeError{message: "Database busy"}), do: true
    def retryable_error?(_), do: false
  end

  defmodule FakeBusyRepo do
    def __adapter__, do: Ecto.Adapters.SQLite3

    def insert_all(_table, _rows, _opts) do
      count = Process.get(:busy_fail_count, 0)

      if count > 0 do
        Process.put(:busy_fail_count, count - 1)
        raise RuntimeError, "Database busy"
      else
        {1, nil}
      end
    end

    def delete_all(_query, _opts) do
      raise RuntimeError, "Database busy"
    end

    def transaction(_fun, _opts) do
      raise RuntimeError, "Database busy"
    end
  end

  defmodule DropOnBusyCache do
    use Nebulex.Cache,
      otp_app: :nebulex_sql,
      adapter: Nebulex.Adapters.SQL
  end

  describe "SQLite busy retry and graceful degradation" do
    test "retries transient busy errors and succeeds once lock clears" do
      pid =
        start_supervised!(
          {DropOnBusyCache,
           name: nil,
           repo: FakeBusyRepo,
           dialect: FlakyBusyDialect,
           busy_retries: 5,
           busy_backoff_ms: 2,
           on_busy: :drop}
        )

      DropOnBusyCache.put_dynamic_cache(pid)
      Process.put(:busy_fail_count, 3)

      assert :ok = DropOnBusyCache.put(:k, :v)
      assert Process.get(:busy_fail_count) == 0
    end

    test "on_busy: :drop degrades gracefully when retries are exhausted" do
      pid =
        start_supervised!(
          {DropOnBusyCache,
           name: nil,
           repo: FakeBusyRepo,
           dialect: FlakyBusyDialect,
           busy_retries: 2,
           busy_backoff_ms: 1,
           on_busy: :drop}
        )

      DropOnBusyCache.put_dynamic_cache(pid)
      Process.put(:busy_fail_count, 10)

      # put_new returns {:ok, false}, delete returns :ok, delete_all returns {:ok, 0}
      assert {:ok, false} = DropOnBusyCache.put_new(:k, :v)
      assert :ok = DropOnBusyCache.delete(:k)
      assert {:ok, 0} = DropOnBusyCache.delete_all()
      assert 0 == DropOnBusyCache.delete_all!()
      assert {:ok, 0} = DropOnBusyCache.delete_all(in: [:a, :b])

      # Counter updates cannot invent an integer value and still return Nebulex.Error
      assert {:error, %Nebulex.Error{reason: %RuntimeError{message: "Database busy"}}} =
               DropOnBusyCache.incr(:counter, 1)
    end

    test "on_busy: :error returns Nebulex.Error when retries are exhausted" do
      pid =
        start_supervised!(
          {DropOnBusyCache,
           name: nil,
           repo: FakeBusyRepo,
           dialect: FlakyBusyDialect,
           busy_retries: 1,
           busy_backoff_ms: 1,
           on_busy: :error}
        )

      DropOnBusyCache.put_dynamic_cache(pid)
      Process.put(:busy_fail_count, 10)

      assert {:error, %Nebulex.Error{reason: %RuntimeError{message: "Database busy"}}} =
               DropOnBusyCache.put_new(:k, :v)
    end
  end
end
