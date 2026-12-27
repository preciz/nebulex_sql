defmodule Nebulex.Adapters.Ecto.Entry do
  @moduledoc """
  Represents a stored cache entry returned when `select: :entry` is passed to
  `c:Nebulex.Cache.get_all/2` or `c:Nebulex.Cache.stream/2`.
  """

  @type t() :: %__MODULE__{
          key: term(),
          value: term(),
          expires_at: integer() | nil,
          touched_at: integer()
        }

  @enforce_keys [:key, :value, :touched_at]
  defstruct [:key, :value, :expires_at, :touched_at]
end
