defmodule Nebulex.Adapters.SQL.GenericDialectTest do
  use NebulexSQL.Test.CacheTestSuite,
    cache: NebulexSQL.Test.GenericCache,
    repo: NebulexSQL.Test.PostgresRepo
end
