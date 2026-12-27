defmodule Nebulex.Adapters.Ecto.CodecTest do
  use ExUnit.Case, async: true

  alias Nebulex.Adapters.Ecto.Codec.Default

  test "encodes and decodes binaries and terms losslessly" do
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
      assert val == val |> Default.encode_value(compress: true) |> Default.decode_value([])

      assert val ==
               val
               |> Default.encode_value(compress: 6)
               |> Default.decode_value(decode_opts: [:safe])
    end
  end

  test "encode_key is deterministic for maps" do
    m1 = Map.new([{:z, 1}, {:a, 2}, {:m, 3}])
    m2 = Map.new([{:a, 2}, {:m, 3}, {:z, 1}])
    assert Default.encode_key(m1, []) == Default.encode_key(m2, [])
  end

  test "raw binaries are not ETF-wrapped" do
    bin = <<1, 2, 3, 4>>
    assert <<?b, 1, 2, 3, 4>> == Default.encode_value(bin, compress: true)
    assert <<?b, 1, 2, 3, 4>> == Default.encode_key(bin, [])
  end

  test "prefix_bounds produces exact inclusive/exclusive byte bounds" do
    assert {<<?b, "foo/">>, <<?b, "foo0">>} = Default.prefix_bounds("foo/", [])
    assert {<<?b>>, <<?c>>} = Default.prefix_bounds("", [])
    assert {<<?b, 255, 255>>, <<?c>>} = Default.prefix_bounds(<<255, 255>>, [])
    assert {<<?b, "a", 255>>, <<?b, "b">>} = Default.prefix_bounds(<<"a", 255>>, [])
  end
end
