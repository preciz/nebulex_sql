defmodule Nebulex.Adapters.SQL.Compressor do
  @moduledoc """
  Behaviour and envelope framing for value compression in `Nebulex.Adapters.SQL`.

  Compression is decoupled from `Nebulex.Adapters.SQL.Codec`, so any codec
  (default or custom) can be paired with any compressor, and both Elixir terms
  and large raw binaries benefit from compression.

  ## Configuration

  Configure compression directly on your cache via `:compression`:

      # Auto-select best built-in (:zstd on Erlang/OTP 28+, else :zlib)
      compression: true

      # Built-in algorithms
      compression: :zstd
      compression: :zlib

      # With options (:level, :min_size, or compressor-specific opts)
      compression: {:zstd, level: 3, min_size: 256}
      compression: {:zlib, level: 6, min_size: 512}

      # Custom compressor module
      compression: MyApp.LZ4Compressor
      compression: {MyApp.LZ4Compressor, min_size: 128}

      # Disabled (default)
      compression: false

  You can also override `:compression` per write on `put/3` and `put_all/3`:

      MyCache.put("big_report", report, compression: :zstd)
      MyCache.put("avatar.jpg", jpeg_bytes, compression: false)

  ## Wire Envelope

  Every stored value is prefixed with a 1-byte compression tag:

    * `0` — uncompressed payload
    * `1` — Zstandard (`Nebulex.Adapters.SQL.Compressor.Zstd`)
    * `2` — Zlib (`Nebulex.Adapters.SQL.Compressor.Zlib`)
    * `3..127` — reserved for future built-in compressors
    * `128..255` — custom compressors (defaults to `255` if `id/0` is omitted)

  Because the tag travels with each stored value, payloads smaller than
  `:min_size` or payloads that do not shrink when compressed are stored
  uncompressed (`0`), and switching between `:zstd`, `:zlib`, and `false` on a
  live cache remains readable without flushing existing entries.

  ## Implementing a Custom Compressor

  Only `c:compress/2` and `c:decompress/2` are required:

      defmodule MyApp.LZ4Compressor do
        @behaviour Nebulex.Adapters.SQL.Compressor

        @impl true
        def compress(data, _state), do: :lz4.compress(data)

        @impl true
        def decompress(data, _state), do: :lz4.decompress(data)
      end

  Optionally implement `c:id/0` (returning an integer in `128..255`) and
  `c:init/1` to validate and prepare options once at cache startup.
  """

  alias Nebulex.Adapters.SQL.Compressor.{Zlib, Zstd}

  @raw_tag 0
  @zstd_tag 1
  @zlib_tag 2
  @default_custom_tag 255
  @default_min_size 256

  @type config() :: %{
          module: module(),
          id: 1..255,
          state: term(),
          min_size: non_neg_integer()
        }

  @type option() ::
          false
          | nil
          | true
          | :zstd
          | :zlib
          | module()
          | {true | :zstd | :zlib | module(), keyword()}

  @doc """
  Compresses `data` using the initialized compressor `state`.
  """
  @callback compress(data :: binary(), state :: term()) :: binary()

  @doc """
  Decompresses `data` using the initialized compressor `state`.
  """
  @callback decompress(data :: binary(), state :: term()) :: binary()

  @doc """
  Returns a unique 1-byte wire tag in `128..255` for custom compressors
  (built-in compressors use `1..127`). Defaults to `255` if not implemented.
  """
  @callback id() :: 1..255

  @doc """
  Validates and prepares compressor-specific options once at cache startup.
  Defaults to `{:ok, opts}` if not implemented.
  """
  @callback init(opts :: keyword()) :: {:ok, term()} | {:error, term()}

  @optional_callbacks [id: 0, init: 1]

  @compile {:inline, wrap: 2, unwrap: 2}

  @doc """
  Returns the default built-in compression algorithm for the current runtime:
  `:zstd` on Erlang/OTP 28+, otherwise `:zlib`.
  """
  @spec default_algorithm() :: :zstd | :zlib
  def default_algorithm do
    if Code.ensure_loaded?(:zstd), do: :zstd, else: :zlib
  end

  @doc """
  Returns `true` if the given built-in algorithm is supported on the current runtime.
  """
  @spec available?(:zstd | :zlib) :: boolean()
  def available?(:zstd), do: Code.ensure_loaded?(:zstd)
  def available?(:zlib), do: true

  @doc """
  NimbleOptions custom validator for the `:compression` cache option.
  """
  @spec validate_option(term()) :: {:ok, config() | nil} | {:error, binary()}
  def validate_option(opt) do
    case resolve(opt) do
      {:ok, config} -> {:ok, config}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  @doc """
  Validates and resolves a compression option into a prepared runtime config map
  (or `nil` when disabled).
  """
  @spec resolve(option() | config()) :: {:ok, config() | nil} | {:error, term()}
  def resolve(false), do: {:ok, nil}
  def resolve(nil), do: {:ok, nil}
  def resolve(%{module: _, id: _, state: _, min_size: _} = config), do: {:ok, config}
  def resolve(true), do: resolve({default_algorithm(), []})
  def resolve({true, opts}) when is_list(opts), do: resolve({default_algorithm(), opts})
  def resolve(:zstd), do: resolve({Zstd, []})
  def resolve(:zlib), do: resolve({Zlib, []})
  def resolve({:zstd, opts}) when is_list(opts), do: resolve({Zstd, opts})
  def resolve({:zlib, opts}) when is_list(opts), do: resolve({Zlib, opts})

  def resolve(mod) when is_atom(mod) and not is_boolean(mod) do
    resolve({mod, []})
  end

  def resolve({mod, opts}) when is_atom(mod) and not is_boolean(mod) and is_list(opts) do
    with :ok <- ensure_compressor_module(mod),
         {:ok, min_size, comp_opts} <- extract_min_size(opts),
         {:ok, id} <- resolve_id(mod),
         {:ok, state} <- init_compressor(mod, comp_opts) do
      {:ok, %{module: mod, id: id, state: state, min_size: min_size}}
    end
  end

  def resolve(other) do
    {:error,
     "expected :compression to be false, nil, true, :zstd, :zlib, a compressor module, " <>
       "or {compressor, opts}, got: #{inspect(other)}"}
  end

  @doc """
  Same as `resolve/1`, raising `ArgumentError` on invalid configuration.
  """
  @spec resolve!(option() | config()) :: config() | nil
  def resolve!(opt) do
    case resolve(opt) do
      {:ok, config} -> config
      {:error, reason} when is_binary(reason) -> raise ArgumentError, reason
      {:error, reason} -> raise ArgumentError, inspect(reason)
    end
  end

  @doc """
  Wraps an encoded payload in the compression envelope, compressing when enabled,
  at least `:min_size` bytes long, and strictly smaller once compressed.
  """
  @spec wrap(binary(), config() | nil) :: binary()
  def wrap(payload, nil) when is_binary(payload) do
    <<@raw_tag, payload::binary>>
  end

  def wrap(payload, %{min_size: min_size})
      when is_binary(payload) and byte_size(payload) < min_size do
    <<@raw_tag, payload::binary>>
  end

  def wrap(payload, %{module: mod, id: id, state: state}) when is_binary(payload) do
    compressed = mod.compress(payload, state)

    if byte_size(compressed) < byte_size(payload) do
      <<id, compressed::binary>>
    else
      <<@raw_tag, payload::binary>>
    end
  end

  @doc """
  Unwraps a stored value envelope, decompressing according to its wire tag.
  """
  @spec unwrap(binary(), config() | nil) :: binary()
  def unwrap(<<@raw_tag, payload::binary>>, _config), do: payload

  def unwrap(<<@zstd_tag, compressed::binary>>, %{module: Zstd, state: state}) do
    Zstd.decompress(compressed, state)
  end

  def unwrap(<<@zstd_tag, compressed::binary>>, _config) do
    Zstd.decompress(compressed, nil)
  end

  def unwrap(<<@zlib_tag, compressed::binary>>, %{module: Zlib, state: state}) do
    Zlib.decompress(compressed, state)
  end

  def unwrap(<<@zlib_tag, compressed::binary>>, _config) do
    Zlib.decompress(compressed, nil)
  end

  def unwrap(<<id, compressed::binary>>, %{module: mod, id: id, state: state}) do
    mod.decompress(compressed, state)
  end

  def unwrap(<<id, _rest::binary>>, _config) do
    raise ArgumentError,
          "cannot decompress cached value with unknown compression tag #{id}; " <>
            "configure the matching :compression module"
  end

  def unwrap(<<>>, _config) do
    raise ArgumentError, "cannot decompress empty cached value envelope"
  end

  ## Helpers

  defp ensure_compressor_module(mod) do
    if Code.ensure_loaded?(mod) and
         function_exported?(mod, :compress, 2) and
         function_exported?(mod, :decompress, 2) do
      :ok
    else
      {:error,
       "expected #{inspect(mod)} to implement Nebulex.Adapters.SQL.Compressor " <>
         "(compress/2 and decompress/2)"}
    end
  end

  defp extract_min_size(opts) do
    if Keyword.keyword?(opts) do
      {min_size, rest} = Keyword.pop(opts, :min_size, @default_min_size)

      if is_integer(min_size) and min_size >= 0 do
        {:ok, min_size, rest}
      else
        {:error, "expected :min_size to be a non-negative integer, got: #{inspect(min_size)}"}
      end
    else
      {:error, "expected compression options to be a keyword list, got: #{inspect(opts)}"}
    end
  end

  defp resolve_id(Zstd), do: {:ok, @zstd_tag}
  defp resolve_id(Zlib), do: {:ok, @zlib_tag}

  defp resolve_id(mod) do
    if function_exported?(mod, :id, 0) do
      id = mod.id()

      if is_integer(id) and id in 128..255 do
        {:ok, id}
      else
        {:error,
         "expected custom compressor #{inspect(mod)}.id/0 to return an integer in 128..255, " <>
           "got: #{inspect(id)}"}
      end
    else
      {:ok, @default_custom_tag}
    end
  end

  defp init_compressor(mod, opts) do
    if function_exported?(mod, :init, 1) do
      mod.init(opts)
    else
      {:ok, opts}
    end
  end
end

defmodule Nebulex.Adapters.SQL.Compressor.Zstd do
  @moduledoc """
  Zstandard compressor backed by Erlang/OTP 28+'s built-in `:zstd` module.

  ## Options

    * `:level` - Compression level integer (`-131_072..22`, defaults to zstd's
      default level `3`). Negative levels trade ratio for extreme speed.
    * `:params` - Optional map of `:zstd` compression parameters (for example,
      `%{checksumFlag: true}` or `%{dictionary: dict}`). Merged with `:level`
      when both are provided.
    * `:decompress_params` - Optional map of `:zstd` decompression parameters
      (for example, `%{dictionary: dict}`).
  """

  @behaviour Nebulex.Adapters.SQL.Compressor

  @compile {:no_warn_undefined, :zstd}
  @compile {:inline, iodata_to_bin: 1}

  @allowed_keys [:level, :params, :decompress_params]

  @impl true
  def id, do: 1

  @impl true
  def init(opts) do
    with :ok <- ensure_zstd_available(),
         :ok <- validate_keys(opts),
         {:ok, compress_params} <- build_compress_params(opts),
         {:ok, decompress_params} <- validate_optional_map(opts, :decompress_params) do
      case {compress_params, decompress_params} do
        {nil, nil} -> {:ok, nil}
        state -> {:ok, state}
      end
    end
  end

  @impl true
  def compress(data, nil) do
    data |> :zstd.compress() |> iodata_to_bin()
  end

  def compress(data, {nil, _decompress_params}) do
    data |> :zstd.compress() |> iodata_to_bin()
  end

  def compress(data, {compress_params, _decompress_params}) do
    data |> :zstd.compress(compress_params) |> iodata_to_bin()
  end

  @impl true
  def decompress(data, {_compress_params, decompress_params}) when is_map(decompress_params) do
    data |> :zstd.decompress(decompress_params) |> iodata_to_bin()
  end

  def decompress(data, _state) do
    data |> :zstd.decompress() |> iodata_to_bin()
  end

  defp ensure_zstd_available do
    if Code.ensure_loaded?(:zstd) do
      :ok
    else
      {:error, "Erlang/OTP 28+ with the :zstd module is required for :zstd compression"}
    end
  end

  defp validate_keys(opts) do
    case Keyword.keys(opts) -- @allowed_keys do
      [] ->
        :ok

      unknown ->
        {:error, "unknown :zstd compression options: #{inspect(unknown)}"}
    end
  end

  defp build_compress_params(opts) do
    with {:ok, base} <- validate_optional_map(opts, :params),
         {:ok, level} <- validate_level(Keyword.get(opts, :level)) do
      cond do
        is_nil(base) and is_nil(level) ->
          {:ok, nil}

        is_nil(level) ->
          {:ok, base}

        true ->
          {:ok, Map.put(base || %{}, :compressionLevel, level)}
      end
    end
  end

  defp validate_level(nil), do: {:ok, nil}

  defp validate_level(level) when is_integer(level) and level in -131_072..22 do
    {:ok, level}
  end

  defp validate_level(other) do
    {:error, "expected :zstd :level to be an integer in -131_072..22, got: #{inspect(other)}"}
  end

  defp validate_optional_map(opts, key) do
    case Keyword.get(opts, key) do
      nil -> {:ok, nil}
      map when is_map(map) -> {:ok, map}
      other -> {:error, "expected :zstd #{inspect(key)} to be a map, got: #{inspect(other)}"}
    end
  end

  defp iodata_to_bin([bin]) when is_binary(bin), do: bin
  defp iodata_to_bin(bin) when is_binary(bin), do: bin
  defp iodata_to_bin(iodata), do: IO.iodata_to_binary(iodata)
end

defmodule Nebulex.Adapters.SQL.Compressor.Zlib do
  @moduledoc """
  Zlib compressor backed by Erlang's built-in `:zlib` module (available on all
  OTP versions).

  ## Options

    * `:level` - Compression level: `:default` (default), `:none`,
      `:best_speed`, `:best_compression`, or an integer in `0..9`.
  """

  @behaviour Nebulex.Adapters.SQL.Compressor

  @allowed_atoms [:default, :none, :best_speed, :best_compression]

  @impl true
  def id, do: 2

  @impl true
  def init(opts) do
    case Keyword.keys(opts) -- [:level] do
      [] ->
        case Keyword.get(opts, :level, :default) do
          level when level in @allowed_atoms ->
            {:ok, level}

          level when is_integer(level) and level in 0..9 ->
            {:ok, level}

          other ->
            {:error,
             "expected :zlib :level to be 0..9 or one of #{inspect(@allowed_atoms)}, " <>
               "got: #{inspect(other)}"}
        end

      unknown ->
        {:error, "unknown :zlib compression options: #{inspect(unknown)}"}
    end
  end

  @impl true
  def compress(data, :default) do
    :zlib.compress(data)
  end

  def compress(data, level) do
    z = :zlib.open()

    try do
      :ok = :zlib.deflateInit(z, level)
      compressed = :zlib.deflate(z, data, :finish)
      :ok = :zlib.deflateEnd(z)
      IO.iodata_to_binary(compressed)
    after
      :zlib.close(z)
    end
  end

  @impl true
  def decompress(data, _state) do
    :zlib.uncompress(data)
  end
end
