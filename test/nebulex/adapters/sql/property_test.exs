defmodule Nebulex.Adapters.SQL.PropertyTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Nebulex.Adapters.SQL.Codec.Default
  alias Nebulex.Adapters.SQL.Compressor
  alias NebulexSQL.Test.{SQLiteCache, SQLiteRepo}

  defp arbitrary_term do
    term()
  end

  defp non_binary_term do
    one_of([
      integer(),
      float(),
      boolean(),
      atom(:alphanumeric),
      list_of(integer(), max_length: 5),
      tuple({atom(:alphanumeric), integer()}),
      map_of(atom(:alphanumeric), integer(), max_length: 4)
    ])
  end

  describe "Codec.Default & Compressor properties" do
    property "encode/decode round-trips for arbitrary terms across compression configs" do
      comp_opts =
        [false, :zlib, {:zlib, level: 1, min_size: 0}] ++
          if(Compressor.available?(:zstd),
            do: [:zstd, {:zstd, level: 1, min_size: 0}],
            else: []
          )

      check all(val <- arbitrary_term(), comp_opt <- member_of(comp_opts)) do
        comp = Compressor.resolve!(comp_opt)
        assert val === val |> Default.encode_key([]) |> Default.decode_key([])

        encoded = val |> Default.encode_value([]) |> Compressor.wrap(comp)
        assert val === encoded |> Compressor.unwrap(comp) |> Default.decode_value([])
        # Built-in envelopes remain decodable even when compression is disabled
        assert val === encoded |> Compressor.unwrap(nil) |> Default.decode_value([])
      end
    end

    property "encode_key is deterministic regardless of map key insertion order" do
      check all(map <- map_of(atom(:alphanumeric), integer(), min_length: 2, max_length: 12)) do
        pairs = Map.to_list(map)
        m1 = Map.new(pairs)
        m2 = Map.new(Enum.reverse(pairs))
        assert m1 == m2
        assert Default.encode_key(m1, []) == Default.encode_key(m2, [])
      end
    end

    property "prefix_bounds matches a binary key iff it starts with prefix" do
      check all(
              prefix <- binary(),
              suffix <- binary(),
              other <- binary()
            ) do
        {low, high} = Default.prefix_bounds(prefix, [])
        assert is_binary(high)
        assert low < high

        matching_key = prefix <> suffix
        encoded_match = Default.encode_key(matching_key, [])
        assert encoded_match >= low and encoded_match < high

        encoded_other = Default.encode_key(other, [])

        starts_with? =
          byte_size(other) >= byte_size(prefix) and
            :binary.part(other, 0, byte_size(prefix)) == prefix

        in_range? = encoded_other >= low and encoded_other < high
        assert in_range? == starts_with?
      end
    end

    property "prefix_bounds never matches non-binary Elixir terms" do
      check all(prefix <- binary(), key <- non_binary_term()) do
        {low, high} = Default.prefix_bounds(prefix, [])
        encoded = Default.encode_key(key, [])
        refute encoded >= low and encoded < high
      end
    end
  end

  describe "Stateful KV model property against SQLiteCache" do
    @tag :property
    property "random KV command sequences match reference map semantics" do
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(SQLiteRepo)

      key_gen = member_of(["a", "b", "c", {:k, 1}, :x])
      val_gen = one_of([integer(), binary(max_length: 16), boolean(), constant(nil)])

      cmd_gen =
        one_of([
          tuple({constant(:put), key_gen, val_gen}),
          tuple({constant(:put_new), key_gen, val_gen}),
          tuple({constant(:replace), key_gen, val_gen}),
          tuple({constant(:delete), key_gen}),
          tuple({constant(:take), key_gen}),
          tuple({constant(:fetch), key_gen}),
          tuple({constant(:has_key?), key_gen})
        ])

      check all(cmds <- list_of(cmd_gen, min_length: 1, max_length: 25), max_runs: 25) do
        SQLiteCache.delete_all!()

        Enum.reduce(cmds, %{}, fn cmd, model ->
          apply_and_verify(cmd, model)
        end)
      end
    end
  end

  defp apply_and_verify({:put, k, v}, model) do
    assert :ok = SQLiteCache.put(k, v)
    Map.put(model, k, v)
  end

  defp apply_and_verify({:put_new, k, v}, model) do
    if Map.has_key?(model, k) do
      assert {:ok, false} = SQLiteCache.put_new(k, v)
      model
    else
      assert {:ok, true} = SQLiteCache.put_new(k, v)
      Map.put(model, k, v)
    end
  end

  defp apply_and_verify({:replace, k, v}, model) do
    if Map.has_key?(model, k) do
      assert {:ok, true} = SQLiteCache.replace(k, v)
      Map.put(model, k, v)
    else
      assert {:ok, false} = SQLiteCache.replace(k, v)
      model
    end
  end

  defp apply_and_verify({:delete, k}, model) do
    assert :ok = SQLiteCache.delete(k)
    Map.delete(model, k)
  end

  defp apply_and_verify({:take, k}, model) do
    case Map.pop(model, k) do
      {nil, _} ->
        if Map.has_key?(model, k) do
          assert {:ok, nil} = SQLiteCache.take(k)
          Map.delete(model, k)
        else
          assert {:error, %Nebulex.KeyError{key: ^k, reason: :not_found}} = SQLiteCache.take(k)
          model
        end

      {val, next_model} ->
        assert {:ok, ^val} = SQLiteCache.take(k)
        next_model
    end
  end

  defp apply_and_verify({:fetch, k}, model) do
    case Map.fetch(model, k) do
      {:ok, val} ->
        assert {:ok, ^val} = SQLiteCache.fetch(k)

      :error ->
        assert {:error, %Nebulex.KeyError{key: ^k, reason: :not_found}} = SQLiteCache.fetch(k)
    end

    model
  end

  defp apply_and_verify({:has_key?, k}, model) do
    assert {:ok, Map.has_key?(model, k)} == SQLiteCache.has_key?(k)
    model
  end
end
