defmodule Nebulex.Adapters.SQL.CompressorTest do
  use ExUnit.Case, async: true

  alias Nebulex.Adapters.SQL.Compressor
  alias Nebulex.Adapters.SQL.Compressor.{Zlib, Zstd}

  defmodule ReverseCompressor do
    @behaviour Nebulex.Adapters.SQL.Compressor

    @impl true
    def compress(data, _state) do
      # Shrinks repeated bytes of the same character into 2 bytes for testing
      case data do
        <<byte, rest::binary>> ->
          if rest == :binary.copy(<<byte>>, byte_size(rest)) and byte_size(data) > 4 do
            <<byte, byte_size(data)::32>>
          else
            data
          end

        _ ->
          data
      end
    end

    @impl true
    def decompress(<<byte, len::32>>, _state) do
      :binary.copy(<<byte>>, len)
    end
  end

  defmodule TaggedCompressor do
    @behaviour Nebulex.Adapters.SQL.Compressor

    @impl true
    def id, do: 150

    @impl true
    def init(opts) do
      case Keyword.get(opts, :xor, 0x5A) do
        n when is_integer(n) and n in 0..255 -> {:ok, n}
        other -> {:error, {:invalid_xor, other}}
      end
    end

    @impl true
    def compress(data, _mask) do
      # Only used with compressible repeated inputs in tests; prefix with magic byte
      Zlib.compress(data, :default)
    end

    @impl true
    def decompress(data, _mask) do
      Zlib.decompress(data, :default)
    end
  end

  defmodule BadIdCompressor do
    @behaviour Nebulex.Adapters.SQL.Compressor

    @impl true
    def id, do: 1

    @impl true
    def compress(data, _state), do: data

    @impl true
    def decompress(data, _state), do: data
  end

  describe "Compressor.resolve/1 and validation" do
    test "resolves built-in shorthands and options" do
      assert {:ok, nil} = Compressor.resolve(false)
      assert {:ok, nil} = Compressor.resolve(nil)

      assert {:ok, %{module: mod, min_size: 256}} = Compressor.resolve(true)
      assert mod in [Zstd, Zlib]

      assert {:ok, %{module: ^mod, min_size: 64}} = Compressor.resolve({true, min_size: 64})

      assert {:ok, %{module: Zlib, id: 2, state: :default, min_size: 256}} =
               Compressor.resolve(:zlib)

      assert {:ok, %{module: Zlib, id: 2, state: 6, min_size: 128}} =
               Compressor.resolve({:zlib, level: 6, min_size: 128})

      assert {:ok, %{module: Zlib, id: 2, state: :best_speed}} =
               Compressor.resolve({:zlib, level: :best_speed})

      if Compressor.available?(:zstd) do
        assert {:ok, %{module: Zstd, id: 1, state: nil, min_size: 256}} =
                 Compressor.resolve(:zstd)

        assert {:ok, %{module: Zstd, id: 1, state: {%{compressionLevel: 5}, nil}, min_size: 0}} =
                 Compressor.resolve({:zstd, level: 5, min_size: 0})

        assert {:ok,
                %{
                  module: Zstd,
                  id: 1,
                  state: {%{checksumFlag: true, compressionLevel: 3}, nil}
                }} =
                 Compressor.resolve({:zstd, level: 3, params: %{checksumFlag: true}})
      end

      assert {:ok, %{module: ReverseCompressor, id: 255, state: [], min_size: 256}} =
               Compressor.resolve(ReverseCompressor)

      assert {:ok, %{module: TaggedCompressor, id: 150, state: 42, min_size: 16}} =
               Compressor.resolve({TaggedCompressor, xor: 42, min_size: 16})

      # Already resolved config passes through idempotently
      resolved = Compressor.resolve!(:zlib)
      assert {:ok, ^resolved} = Compressor.resolve(resolved)
    end

    test "rejects invalid configurations" do
      assert {:error, _} = Compressor.resolve(:unknown)
      assert {:error, _} = Compressor.resolve(123)
      assert {:error, _} = Compressor.resolve({:zlib, level: 10})
      assert {:error, _} = Compressor.resolve({:zlib, unknown: 1})
      assert {:error, _} = Compressor.resolve({:zlib, min_size: -1})
      assert {:error, _} = Compressor.resolve({:zlib, [:not_kw]})
      assert {:error, _} = Compressor.resolve({:zstd, level: 99})
      assert {:error, _} = Compressor.resolve({:zstd, params: :not_a_map})
      assert {:error, _} = Compressor.resolve({:zstd, decompress_params: :not_a_map})
      assert {:error, _} = Compressor.resolve({:zstd, bad_opt: true})
      assert {:error, _} = Compressor.resolve(BadIdCompressor)
      assert {:error, {:invalid_xor, :bad}} = Compressor.resolve({TaggedCompressor, xor: :bad})

      assert_raise ArgumentError, fn ->
        Compressor.resolve!({:zlib, level: 99})
      end
    end
  end

  describe "wrap/2 and unwrap/2" do
    test "stores uncompressed tag 0 when disabled, below min_size, or incompressible" do
      small = "hello"
      assert <<0, ^small::binary>> = Compressor.wrap(small, nil)
      assert small == small |> Compressor.wrap(nil) |> Compressor.unwrap(nil)

      zstd_cfg = Compressor.resolve!({:zstd, min_size: 64})
      assert <<0, ^small::binary>> = Compressor.wrap(small, zstd_cfg)

      # Random bytes do not shrink, so envelope falls back to uncompressed tag 0
      incompressible = :crypto.strong_rand_bytes(2_048)
      wrapped = Compressor.wrap(incompressible, zstd_cfg)
      assert <<0, ^incompressible::binary>> = wrapped
      assert incompressible == Compressor.unwrap(wrapped, zstd_cfg)
    end

    test "compresses and decompresses with :zstd and :zlib across levels" do
      payload = String.duplicate("nebulex_sql compression payload ", 200)

      configs =
        [
          Compressor.resolve!(:zlib),
          Compressor.resolve!({:zlib, level: 1, min_size: 0}),
          Compressor.resolve!({:zlib, level: 9, min_size: 0})
        ] ++
          if Compressor.available?(:zstd) do
            [
              Compressor.resolve!(:zstd),
              Compressor.resolve!({:zstd, level: 1, min_size: 0}),
              Compressor.resolve!({:zstd, level: -2, min_size: 0}),
              Compressor.resolve!({:zstd, params: %{checksumFlag: true}, min_size: 0})
            ]
          else
            []
          end

      for cfg <- configs do
        wrapped = Compressor.wrap(payload, cfg)
        assert <<tag, _::binary>> = wrapped
        assert tag == cfg.id
        assert byte_size(wrapped) < div(byte_size(payload), 4)
        assert payload == Compressor.unwrap(wrapped, cfg)
      end
    end

    test "built-in algorithms can be decoded regardless of current write compressor" do
      payload = String.duplicate("zero-downtime migration payload ", 100)
      zlib_cfg = Compressor.resolve!(:zlib)
      zlib_wrapped = Compressor.wrap(payload, zlib_cfg)

      # Unwrap zlib payload when compression is disabled or switched to :zstd
      assert payload == Compressor.unwrap(zlib_wrapped, nil)

      if Compressor.available?(:zstd) do
        zstd_cfg = Compressor.resolve!(:zstd)
        zstd_wrapped = Compressor.wrap(payload, zstd_cfg)

        assert payload == Compressor.unwrap(zlib_wrapped, zstd_cfg)
        assert payload == Compressor.unwrap(zstd_wrapped, nil)
        assert payload == Compressor.unwrap(zstd_wrapped, zlib_cfg)
      end
    end

    test "custom compressors round-trip and raise clearly when tag is unknown" do
      cfg = Compressor.resolve!({ReverseCompressor, min_size: 0})
      payload = String.duplicate("a", 500)
      wrapped = Compressor.wrap(payload, cfg)

      assert <<255, _::binary>> = wrapped
      assert byte_size(wrapped) == 6
      assert payload == Compressor.unwrap(wrapped, cfg)

      assert_raise ArgumentError, ~r/unknown compression tag 255/, fn ->
        Compressor.unwrap(wrapped, nil)
      end

      assert_raise ArgumentError, ~r/empty cached value envelope/, fn ->
        Compressor.unwrap(<<>>, nil)
      end
    end
  end
end
