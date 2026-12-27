defmodule Nebulex.Adapters.Ecto.GC do
  @moduledoc """
  Garbage collection process for `Nebulex.Adapters.Ecto`.

  Always runs as the cache's supervised child process. When `:gc_interval` is
  configured, periodically sweeps expired rows and enforces `:max_size` (if set).
  When `:gc_interval` is `nil`, remains idle with zero background DB traffic so
  external schedulers (such as Oban cron) can invoke `run/1` or
  `MyCache.delete_all(query: :expired)` on their own cadence.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Nebulex.Adapter
  alias Nebulex.Adapters.Common.Info.Stats
  alias Nebulex.Time

  @type sweep_result() :: %{expired: non_neg_integer(), evicted: non_neg_integer()}

  @doc false
  def start_link(meta) do
    GenServer.start_link(__MODULE__, meta)
  end

  @doc """
  Runs a garbage collection sweep immediately for the given cache module,
  dynamic cache name/PID, or `adapter_meta`.

  Deletes expired entries and, if `:max_size` is configured, evicts the oldest
  entries by `touched_at`.
  """
  @spec run(atom() | pid() | Adapter.adapter_meta()) :: {:ok, sweep_result()} | {:error, term()}
  def run(cache_or_meta) do
    meta = resolve_meta(cache_or_meta)
    {:ok, sweep(meta)}
  rescue
    e -> {:error, e}
  end

  ## GenServer callbacks

  @impl true
  def init(meta) do
    timer = schedule_gc(meta.gc_interval)
    {:ok, %{meta: meta, timer: timer}}
  end

  @impl true
  def handle_info(:gc, %{meta: meta} = state) do
    try do
      sweep(meta)
    rescue
      error ->
        Logger.warning(
          "Nebulex.Adapters.Ecto.GC sweep failed for #{inspect(meta.table)}: #{Exception.message(error)}"
        )
    end

    {:noreply, %{state | timer: schedule_gc(meta.gc_interval)}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  ## Sweep implementation

  @doc false
  @spec sweep(Adapter.adapter_meta()) :: sweep_result()
  def sweep(%{
        repo: repo,
        table: table,
        prefix: prefix,
        dialect: dialect,
        max_size: max_size,
        repo_opts: repo_opts,
        stats_counter: stats_counter
      }) do
    now = Time.now()
    source = table_source(table, prefix)

    {expired, _} =
      from(c in source, where: not is_nil(c.expires_at) and c.expires_at <= ^now)
      |> repo.delete_all(repo_opts)

    if stats_counter && expired > 0 do
      Stats.incr(stats_counter, [:expirations, :evictions, :deletions], expired)
    end

    evicted =
      if is_integer(max_size) and max_size > 0 do
        count = dialect.delete_overflow(repo, source, max_size, repo_opts)

        if stats_counter && count > 0 do
          Stats.incr(stats_counter, [:evictions, :deletions], count)
        end

        count
      else
        0
      end

    %{expired: expired, evicted: evicted}
  end

  defp table_source(table, nil), do: from(c in table)
  defp table_source(table, prefix), do: %{from(c in table) | prefix: prefix}

  defp schedule_gc(nil), do: nil

  defp schedule_gc(interval) when is_integer(interval) and interval > 0 do
    Process.send_after(self(), :gc, interval)
  end

  defp resolve_meta(%{repo: _, table: _} = meta), do: meta

  defp resolve_meta(cache_or_pid) when is_atom(cache_or_pid) or is_pid(cache_or_pid) do
    name =
      if is_atom(cache_or_pid) and function_exported?(cache_or_pid, :get_dynamic_cache, 0) do
        cache_or_pid.get_dynamic_cache()
      else
        cache_or_pid
      end

    Adapter.lookup_meta(name)
  end
end
