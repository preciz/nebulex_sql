defmodule Nebulex.Adapters.SQL.Query do
  @moduledoc """
  Composable Ecto query helpers for `Nebulex.Adapters.SQL`.

  Queries built with this module can be passed directly to
  `c:Nebulex.Cache.get_all/2`, `c:Nebulex.Cache.count_all/2`,
  `c:Nebulex.Cache.delete_all/2`, and `c:Nebulex.Cache.stream/2`:

      import Ecto.Query
      alias Nebulex.Adapters.SQL.Query, as: CacheQuery

      query =
        MyCache
        |> CacheQuery.base()
        |> CacheQuery.alive()
        |> CacheQuery.prefix("manual-ingestion/")
        |> order_by([c], desc: c.key)
        |> limit(20)

      {:ok, values} = MyCache.get_all(query: query, select: :value)
  """

  import Ecto.Query

  alias Nebulex.Adapter
  alias Nebulex.Adapters.SQL.Codec
  alias Nebulex.Time

  @doc """
  Returns a base `%Ecto.Query{}` targeting the cache's backing table (including
  any configured `:prefix`).

  Accepts a cache module, cache process name/PID, or `adapter_meta` map.
  """
  @spec base(atom() | pid() | Adapter.adapter_meta()) :: Ecto.Query.t()
  def base(cache_or_meta) do
    %{table: table, prefix: prefix} = resolve_meta(cache_or_meta)
    query = from(c in table)
    if prefix, do: %{query | prefix: prefix}, else: query
  end

  @doc """
  Filters the query to entries that have not expired as of `now` (Unix ms).
  """
  @spec alive(Ecto.Queryable.t(), integer()) :: Ecto.Query.t()
  def alive(query, now \\ Time.now()) do
    from(c in query, where: is_nil(c.expires_at) or c.expires_at > ^now)
  end

  @doc """
  Filters the query to entries that have expired as of `now` (Unix ms).
  """
  @spec expired(Ecto.Queryable.t(), integer()) :: Ecto.Query.t()
  def expired(query, now \\ Time.now()) do
    from(c in query, where: not is_nil(c.expires_at) and c.expires_at <= ^now)
  end

  @doc """
  Filters the query to binary keys starting with `binary_prefix`, using an
  index-accelerated byte range scan (`key >= low AND key < high`).
  """
  @spec prefix(Ecto.Queryable.t(), binary(), atom() | pid() | Adapter.adapter_meta() | keyword()) ::
          Ecto.Query.t()
  def prefix(query, binary_prefix, cache_or_meta_or_opts \\ [])

  def prefix(query, binary_prefix, opts) when is_binary(binary_prefix) and is_list(opts) do
    %{module: codec, state: codec_state} =
      opts
      |> Keyword.get(:codec, Codec.Default)
      |> Codec.resolve!()

    apply_prefix(query, binary_prefix, codec, codec_state)
  end

  def prefix(query, binary_prefix, cache_or_meta) when is_binary(binary_prefix) do
    %{codec: codec, codec_state: codec_state} = resolve_meta(cache_or_meta)
    apply_prefix(query, binary_prefix, codec, codec_state)
  end

  @doc false
  @spec apply_prefix(Ecto.Queryable.t(), binary(), module(), term()) :: Ecto.Query.t()
  def apply_prefix(query, binary_prefix, codec, codec_state) do
    case codec.prefix_bounds(binary_prefix, codec_state) do
      {low, nil} ->
        from(c in query, where: c.key >= ^low)

      {low, high} ->
        from(c in query, where: c.key >= ^low and c.key < ^high)
    end
  end

  defp resolve_meta(%{table: _} = meta), do: meta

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
