defmodule Nebulex.Adapters.SQL.Codec do
  @moduledoc """
  Behaviour for serializing and deserializing cache keys and values in
  `Nebulex.Adapters.SQL`.

  The default implementation is `Nebulex.Adapters.SQL.Codec.Default`.
  Implement this behaviour to customize wire representation (for example,
  human-readable string keys, JSON values, Protobuf, or encryption).

  Compression is handled orthogonally by `Nebulex.Adapters.SQL.Compressor`,
  so custom codecs automatically work with `:compression` without implementing
  compression themselves.

  ## Configuration

      # Default codec
      codec: Nebulex.Adapters.SQL.Codec.Default

      # Default codec with options
      codec: {Nebulex.Adapters.SQL.Codec.Default, decode_opts: [:safe]}
      codec: {Nebulex.Adapters.SQL.Codec.Default, decode_fun: &Plug.Crypto.non_executable_binary_to_term/1}

      # Custom codec
      codec: MyApp.JsonCodec
      codec: {MyApp.JsonCodec, keys: :atoms!}
  """

  @type config() :: %{module: module(), state: term()}
  @type option() :: module() | {module(), keyword()}

  @doc """
  Validates and prepares codec options once at cache startup.

  Returns `{:ok, state}` (which is passed as the second argument to all other
  callbacks) or `{:error, reason}`. Defaults to `{:ok, opts}` if not implemented.
  """
  @callback init(opts :: keyword()) :: {:ok, term()} | {:error, term()}

  @doc """
  Encodes a cache key into a binary or database column value.
  """
  @callback encode_key(key :: term(), state :: term()) :: binary()

  @doc """
  Decodes a stored key back into an Elixir term.
  """
  @callback decode_key(encoded :: binary(), state :: term()) :: term()

  @doc """
  Encodes a cache value into a binary for storage.
  """
  @callback encode_value(value :: term(), state :: term()) :: binary()

  @doc """
  Decodes a stored value back into an Elixir term.
  """
  @callback decode_value(encoded :: binary(), state :: term()) :: term()

  @doc """
  Returns `{lower_inclusive, upper_exclusive}` bounds for an index-accelerated
  range scan matching all binary keys starting with `prefix`.

  If `upper_exclusive` is `nil`, no upper bound is applied.
  """
  @callback prefix_bounds(prefix :: binary(), state :: term()) :: {binary(), binary() | nil}

  @optional_callbacks [init: 1, prefix_bounds: 2]

  @doc """
  NimbleOptions custom validator for the `:codec` cache option.
  """
  @spec validate_option(term()) :: {:ok, config()} | {:error, binary()}
  def validate_option(opt) do
    case resolve(opt) do
      {:ok, config} -> {:ok, config}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  @doc """
  Validates and initializes a codec option into `%{module: mod, state: state}`.
  """
  @spec resolve(option() | config()) :: {:ok, config()} | {:error, term()}
  def resolve(%{module: _, state: _} = config), do: {:ok, config}

  def resolve(mod) when is_atom(mod) and not is_boolean(mod) and not is_nil(mod) do
    resolve({mod, []})
  end

  def resolve({mod, opts})
      when is_atom(mod) and not is_boolean(mod) and not is_nil(mod) and is_list(opts) do
    with :ok <- ensure_codec_module(mod),
         :ok <- ensure_keyword_opts(opts),
         {:ok, state} <- init_codec(mod, opts) do
      {:ok, %{module: mod, state: state}}
    end
  end

  def resolve(other) do
    {:error, "expected :codec to be a codec module or {module, opts}, got: #{inspect(other)}"}
  end

  @doc """
  Same as `resolve/1`, raising `ArgumentError` on invalid configuration.
  """
  @spec resolve!(option() | config()) :: config()
  def resolve!(opt) do
    case resolve(opt) do
      {:ok, config} -> config
      {:error, reason} when is_binary(reason) -> raise ArgumentError, reason
      {:error, reason} -> raise ArgumentError, inspect(reason)
    end
  end

  defp ensure_codec_module(mod) do
    if Code.ensure_loaded?(mod) and
         function_exported?(mod, :encode_key, 2) and
         function_exported?(mod, :decode_key, 2) and
         function_exported?(mod, :encode_value, 2) and
         function_exported?(mod, :decode_value, 2) do
      :ok
    else
      {:error,
       "expected #{inspect(mod)} to implement Nebulex.Adapters.SQL.Codec " <>
         "(encode_key/2, decode_key/2, encode_value/2, decode_value/2)"}
    end
  end

  defp ensure_keyword_opts(opts) do
    if Keyword.keyword?(opts) do
      :ok
    else
      {:error, "expected codec options to be a keyword list, got: #{inspect(opts)}"}
    end
  end

  defp init_codec(mod, opts) do
    if function_exported?(mod, :init, 1) do
      mod.init(opts)
    else
      {:ok, opts}
    end
  end
end

defmodule Nebulex.Adapters.SQL.Codec.Default do
  @moduledoc """
  Default key/value codec for `Nebulex.Adapters.SQL`.

  ## Wire format

    * **Keys**:
      * Binaries are stored as `<<?b, key::binary>>`, preserving exact byte order
        for B-tree index prefix scans (`{:prefix, prefix}`) and avoiding UTF-8
        collation overhead or NUL-byte rejections.
      * All other Elixir terms are stored as
        `<<?t, :erlang.term_to_binary(key, [:deterministic])>>`, ensuring
        canonical byte representation for maps and structs.

    * **Values**:
      * Binaries are stored as `<<?b, value::binary>>` with zero ETF wrapping.
      * All other Elixir terms are stored as
        `<<?t, :erlang.term_to_binary(value)>>`.

  Value compression is configured separately via the top-level `:compression`
  option (see `Nebulex.Adapters.SQL.Compressor`).

  ## Options

  Passed via `codec: {Nebulex.Adapters.SQL.Codec.Default, opts}`:

    * `:decode_opts` - Options passed to `:erlang.binary_to_term/2` when
      decoding ETF keys and values (for example, `[:safe]`). Defaults to `[]`.
      Cannot be combined with `:decode_fun`.
    * `:decode_fun` - A 1-arity function (`(binary() -> term())`) or
      `{module, function}` tuple (exported with arity 1) used instead of
      `:erlang.binary_to_term/1` to decode ETF keys and values (for example,
      `&Plug.Crypto.non_executable_binary_to_term/1` or
      `{Plug.Crypto, :non_executable_binary_to_term}`). Raw binaries
      (`<<?b, ...>>`) still bypass term decoding. Cannot be combined with
      non-empty `:decode_opts`.
  """

  @behaviour Nebulex.Adapters.SQL.Codec

  import Bitwise

  @bin_tag ?b
  @term_tag ?t
  @allowed_keys [:decode_opts, :decode_fun]

  @compile {:inline, encode_key: 2, decode_key: 2, encode_value: 2, decode_value: 2}

  @impl true
  def init(opts) do
    case Keyword.keys(opts) -- @allowed_keys do
      [] ->
        validate_decode_config(
          Keyword.fetch(opts, :decode_fun),
          Keyword.fetch(opts, :decode_opts)
        )

      unknown ->
        {:error, "unknown Codec.Default options: #{inspect(unknown)}"}
    end
  end

  defp validate_decode_config(:error, :error), do: {:ok, []}

  defp validate_decode_config(:error, {:ok, decode_opts}) when is_list(decode_opts) do
    {:ok, decode_opts}
  end

  defp validate_decode_config(:error, {:ok, other}) do
    {:error, "expected :decode_opts to be a list, got: #{inspect(other)}"}
  end

  defp validate_decode_config({:ok, _fun}, {:ok, [_ | _]}) do
    {:error,
     "cannot specify both :decode_fun and non-empty :decode_opts; " <>
       ":decode_opts is ignored when :decode_fun is set"}
  end

  defp validate_decode_config({:ok, fun}, {:ok, []}) do
    validate_decode_fun(fun)
  end

  defp validate_decode_config({:ok, _fun}, {:ok, other}) do
    {:error, "expected :decode_opts to be a list, got: #{inspect(other)}"}
  end

  defp validate_decode_config({:ok, fun}, :error) do
    validate_decode_fun(fun)
  end

  defp validate_decode_fun(fun) when is_function(fun, 1), do: {:ok, fun}

  defp validate_decode_fun({mod, fun}) when is_atom(mod) and is_atom(fun) do
    if Code.ensure_loaded?(mod) and function_exported?(mod, fun, 1) do
      {:ok, Function.capture(mod, fun, 1)}
    else
      {:error,
       "expected :decode_fun {#{inspect(mod)}, #{inspect(fun)}} to be an exported 1-arity function"}
    end
  end

  defp validate_decode_fun(other) do
    {:error,
     "expected :decode_fun to be a 1-arity function or {module, function} tuple, " <>
       "got: #{inspect(other)}"}
  end

  @impl true
  def encode_key(key, _state) when is_binary(key) do
    <<@bin_tag, key::binary>>
  end

  def encode_key(key, _state) do
    <<@term_tag, :erlang.term_to_binary(key, [:deterministic])::binary>>
  end

  @impl true
  def decode_key(<<@bin_tag, rest::binary>>, _state), do: rest

  def decode_key(<<@term_tag, rest::binary>>, decode_opts) do
    decode_term(rest, decode_opts)
  end

  @impl true
  def encode_value(value, _state) when is_binary(value) do
    <<@bin_tag, value::binary>>
  end

  def encode_value(value, _state) do
    <<@term_tag, :erlang.term_to_binary(value)::binary>>
  end

  @impl true
  def decode_value(<<@bin_tag, rest::binary>>, _state), do: rest

  def decode_value(<<@term_tag, rest::binary>>, decode_opts) do
    decode_term(rest, decode_opts)
  end

  @impl true
  def prefix_bounds(prefix, _state) when is_binary(prefix) do
    lower = <<@bin_tag, prefix::binary>>
    {lower, next_byte_prefix(lower)}
  end

  defp decode_term(bin, []), do: :erlang.binary_to_term(bin)
  defp decode_term(bin, fun) when is_function(fun, 1), do: fun.(bin)
  defp decode_term(bin, decode_opts), do: :erlang.binary_to_term(bin, decode_opts)

  # Computes the smallest binary strictly greater than every binary sharing `prefix`.
  # Because `lower` always starts with `@bin_tag` (98 < 255), an upper bound always exists.
  defp next_byte_prefix(bin) do
    next_byte_prefix(bin, byte_size(bin) - 1)
  end

  defp next_byte_prefix(bin, idx) do
    case :binary.at(bin, idx) do
      255 ->
        next_byte_prefix(bin, idx - 1)

      byte ->
        <<:binary.part(bin, 0, idx)::binary, byte + 1 &&& 0xFF>>
    end
  end
end
