defmodule Nebulex.Adapters.Ecto.Codec do
  @moduledoc """
  Behaviour for encoding and decoding cache keys and values stored in Ecto.

  The default implementation is `Nebulex.Adapters.Ecto.Codec.Default`.
  Implement this behaviour to customize wire representation (for example,
  human-readable string keys, JSON values, encryption, or custom compression).
  """

  @doc """
  Encodes a cache key into a binary or database column value.
  """
  @callback encode_key(key :: term(), opts :: keyword()) :: binary()

  @doc """
  Decodes a stored key back into an Elixir term.
  """
  @callback decode_key(encoded :: binary(), opts :: keyword()) :: term()

  @doc """
  Encodes a cache value into a binary for storage.
  """
  @callback encode_value(value :: term(), opts :: keyword()) :: binary()

  @doc """
  Decodes a stored value back into an Elixir term.
  """
  @callback decode_value(encoded :: binary(), opts :: keyword()) :: term()

  @doc """
  Returns `{lower_inclusive, upper_exclusive}` bounds for an index-accelerated
  range scan matching all binary keys starting with `prefix`.

  If `upper_exclusive` is `nil`, no upper bound is applied.
  """
  @callback prefix_bounds(prefix :: binary(), opts :: keyword()) :: {binary(), binary() | nil}

  @optional_callbacks [prefix_bounds: 2]
end

defmodule Nebulex.Adapters.Ecto.Codec.Default do
  @moduledoc """
  Default key/value codec for `Nebulex.Adapters.Ecto`.

  ## Wire format

    * **Keys**:
      * Binaries are stored as `<<?b, key::binary>>`, preserving exact byte order
        for B-tree index prefix scans (`{:prefix, prefix}`) and avoiding UTF-8
        collation overhead or NUL-byte rejections.
      * All other Elixir terms are stored as
        `<<?t, :erlang.term_to_binary(key, [:deterministic])>>`, ensuring
        canonical byte representation for maps and structs.

    * **Values**:
      * Binaries are stored as `<<?b, value::binary>>` with zero ETF wrapping or
        redundant compression.
      * All other Elixir terms are stored as
        `<<?t, :erlang.term_to_binary(value, encode_opts)>>`.

  ## Options (`:codec_opts`)

    * `:compress` - Controls zlib compression for non-binary values. Accepts:
      * `false` (default) - no compression.
      * `true` - standard ETF compression (`[:compressed]`).
      * `1..9` - explicit zlib compression level (`[compressed: level]`).
    * `:decode_opts` - Options passed to `:erlang.binary_to_term/2` when
      decoding ETF keys and values (e.g., `[:safe]`). Defaults to `[]`.
  """

  @behaviour Nebulex.Adapters.Ecto.Codec

  import Bitwise

  @bin_tag ?b
  @term_tag ?t

  @compile {:inline, encode_key: 2, decode_key: 2, encode_value: 2, decode_value: 2}

  @impl true
  def encode_key(key, _opts) when is_binary(key) do
    <<@bin_tag, key::binary>>
  end

  def encode_key(key, _opts) do
    <<@term_tag, :erlang.term_to_binary(key, [:deterministic])::binary>>
  end

  @impl true
  def decode_key(<<@bin_tag, rest::binary>>, _opts), do: rest

  def decode_key(<<@term_tag, rest::binary>>, opts) do
    decode_term(rest, opts)
  end

  @impl true
  def encode_value(value, _opts) when is_binary(value) do
    <<@bin_tag, value::binary>>
  end

  def encode_value(value, []) do
    <<@term_tag, :erlang.term_to_binary(value)::binary>>
  end

  def encode_value(value, opts) do
    case Keyword.get(opts, :compress, false) do
      false ->
        <<@term_tag, :erlang.term_to_binary(value)::binary>>

      true ->
        <<@term_tag, :erlang.term_to_binary(value, [:compressed])::binary>>

      level when is_integer(level) and level in 1..9 ->
        <<@term_tag, :erlang.term_to_binary(value, compressed: level)::binary>>
    end
  end

  @impl true
  def decode_value(<<@bin_tag, rest::binary>>, _opts), do: rest

  def decode_value(<<@term_tag, rest::binary>>, opts) do
    decode_term(rest, opts)
  end

  @impl true
  def prefix_bounds(prefix, _opts) when is_binary(prefix) do
    lower = <<@bin_tag, prefix::binary>>
    {lower, next_byte_prefix(lower)}
  end

  defp decode_term(bin, []), do: :erlang.binary_to_term(bin)

  defp decode_term(bin, opts) do
    case Keyword.get(opts, :decode_opts, []) do
      [] -> :erlang.binary_to_term(bin)
      decode_opts -> :erlang.binary_to_term(bin, decode_opts)
    end
  end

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
