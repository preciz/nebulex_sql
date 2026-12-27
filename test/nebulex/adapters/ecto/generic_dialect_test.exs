defmodule Nebulex.Adapters.Ecto.GenericDialectTest do
  use NebulexEcto.Test.CacheTestSuite,
    cache: NebulexEcto.Test.GenericCache,
    repo: NebulexEcto.Test.PostgresRepo
end
