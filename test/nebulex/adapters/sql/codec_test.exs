defmodule Nebulex.Adapters.SQL.CodecTest do
  use ExUnit.Case, async: true

  alias Nebulex.Adapters.SQL.Codec
  alias Nebulex.Adapters.SQL.Codec.Default

  defmodule StatefulCodec do
    @behaviour Nebulex.Adapters.SQL.Codec

    @impl true
    def init(opts) do
      case Keyword.get(opts, :prefix) do
        p when is_binary(p) -> {:ok, p}
        _ -> {:error, "expected :prefix binary"}
      end
    end

    @impl true
    def encode_key(k, prefix), do: prefix <> :erlang.term_to_binary(k, [:deterministic])

    @impl true
    def decode_key(b, prefix) do
      ^prefix = binary_part(b, 0, byte_size(prefix))

      b
      |> binary_part(byte_size(prefix), byte_size(b) - byte_size(prefix))
      |> :erlang.binary_to_term()
    end

    @impl true
    def encode_value(v, _prefix), do: :erlang.term_to_binary(v)

    @impl true
    def decode_value(b, _prefix), do: :erlang.binary_to_term(b)
  end

  defmodule StrictTermDecoder do
    def decode(bin) do
      term = :erlang.binary_to_term(bin)
      reject_executable!(term)
      term
    end

    defp reject_executable!(term) when is_function(term) do
      raise ArgumentError, "executable term rejected"
    end

    defp reject_executable!(term) when is_tuple(term) do
      term |> Tuple.to_list() |> Enum.each(&reject_executable!/1)
    end

    defp reject_executable!(term) when is_list(term) do
      Enum.each(term, &reject_executable!/1)
    end

    defp reject_executable!(term) when is_map(term) do
      Enum.each(term, fn {k, v} ->
        reject_executable!(k)
        reject_executable!(v)
      end)
    end

    defp reject_executable!(_), do: :ok
  end

  test "encodes and decodes binaries and terms losslessly" do
    %{state: safe_state} = Codec.resolve!({Default, decode_opts: [:safe]})

    for val <- [
          "",
          "hello",
          <<0, 1, 255>>,
          :atom,
          42,
          nil,
          false,
          %{a: 1, b: [2, 3]},
          {:ok, "tuple"}
        ] do
      assert val == val |> Default.encode_key([]) |> Default.decode_key([])
      assert val == val |> Default.encode_value([]) |> Default.decode_value([])
      assert val == val |> Default.encode_value(safe_state) |> Default.decode_value(safe_state)
    end
  end

  test "encode_key is deterministic for maps" do
    m1 = Map.new([{:z, 1}, {:a, 2}, {:m, 3}])
    m2 = Map.new([{:a, 2}, {:m, 3}, {:z, 1}])
    assert Default.encode_key(m1, []) == Default.encode_key(m2, [])
  end

  test "raw binaries are not ETF-wrapped" do
    bin = <<1, 2, 3, 4>>
    assert <<?b, 1, 2, 3, 4>> == Default.encode_value(bin, [])
    assert <<?b, 1, 2, 3, 4>> == Default.encode_key(bin, [])
  end

  test "prefix_bounds produces exact inclusive/exclusive byte bounds" do
    assert {<<?b, "foo/">>, <<?b, "foo0">>} = Default.prefix_bounds("foo/", [])
    assert {<<?b>>, <<?c>>} = Default.prefix_bounds("", [])
    assert {<<?b, 255, 255>>, <<?c>>} = Default.prefix_bounds(<<255, 255>>, [])
    assert {<<?b, "a", 255>>, <<?b, "b">>} = Default.prefix_bounds(<<"a", 255>>, [])
  end

  test "Codec.resolve/1 and resolve!/1 validate modules and options" do
    assert {:ok, %{module: Default, state: []}} = Codec.resolve(Default)

    assert {:ok, %{module: Default, state: [:safe]}} =
             Codec.resolve({Default, decode_opts: [:safe]})

    assert {:ok, %{module: Default, state: []}} = Codec.resolve(%{module: Default, state: []})

    assert {:ok, %{module: StatefulCodec, state: "v1:"}} =
             Codec.resolve({StatefulCodec, prefix: "v1:"})

    assert {:error, _} = Codec.resolve({Default, unknown_opt: true})
    assert {:error, _} = Codec.resolve({Default, decode_opts: :not_a_list})
    assert {:error, _} = Codec.resolve({Default, [:not_a_keyword]})
    assert {:error, _} = Codec.resolve(NonExistentCodec)
    assert {:error, _} = Codec.resolve({StatefulCodec, prefix: 123})
    assert {:error, _} = Codec.resolve(123)

    assert_raise ArgumentError, fn ->
      Codec.resolve!({Default, bad: true})
    end
  end

  test ":decode_fun decodes ETF terms via 1-arity function or {mod, fun} and skips raw binaries" do
    %{state: fun_state} = Codec.resolve!({Default, decode_fun: &StrictTermDecoder.decode/1})

    %{state: mf_state} =
      Codec.resolve!({Default, decode_fun: {StrictTermDecoder, :decode}, decode_opts: []})

    for state <- [fun_state, mf_state],
        val <- [:atom, 42, nil, false, %{a: 1, b: [2, 3]}, {:ok, "tuple"}] do
      assert val == val |> Default.encode_key(state) |> Default.decode_key(state)
      assert val == val |> Default.encode_value(state) |> Default.decode_value(state)
    end

    # Raw binaries must never invoke :decode_fun
    %{state: boom_state} =
      Codec.resolve!(
        {Default, decode_fun: fn _ -> raise "must not be called for raw binaries" end}
      )

    for bin <- ["", "hello", <<0, 1, 255>>] do
      assert bin == bin |> Default.encode_key(boom_state) |> Default.decode_key(boom_state)
      assert bin == bin |> Default.encode_value(boom_state) |> Default.decode_value(boom_state)
    end

    # Rejects invalid/executable terms decoded via :decode_fun
    encoded_fn = Default.encode_value(fn -> :nope end, fun_state)

    assert_raise ArgumentError, "executable term rejected", fn ->
      Default.decode_value(encoded_fn, fun_state)
    end

    encoded_fn_key = Default.encode_key({:bad, fn -> :nope end}, mf_state)

    assert_raise ArgumentError, "executable term rejected", fn ->
      Default.decode_key(encoded_fn_key, mf_state)
    end
  end

  test ":decode_fun validates types, exports, and mutual exclusion with :decode_opts" do
    assert {:error, msg} =
             Codec.resolve(
               {Default, decode_fun: &StrictTermDecoder.decode/1, decode_opts: [:safe]}
             )

    assert msg =~ "cannot specify both :decode_fun and non-empty :decode_opts"

    assert {:error, _} =
             Codec.resolve({Default, decode_fun: &StrictTermDecoder.decode/1, decode_opts: :bad})

    assert {:error, _} = Codec.resolve({Default, decode_fun: nil})
    assert {:error, _} = Codec.resolve({Default, decode_fun: 123})
    assert {:error, _} = Codec.resolve({Default, decode_fun: &+/2})
    assert {:error, _} = Codec.resolve({Default, decode_fun: {NonExistentMod, :decode}})
    assert {:error, _} = Codec.resolve({Default, decode_fun: {StrictTermDecoder, :missing}})
  end
end
