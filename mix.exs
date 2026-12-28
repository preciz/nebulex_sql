defmodule NebulexSQL.MixProject do
  use Mix.Project

  @version "0.3.1"
  @source_url "https://github.com/preciz/nebulex_sql"

  def project do
    [
      app: :nebulex_sql,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      package: package(),
      docs: docs(),
      test_coverage: [
        threshold: 90,
        ignore_modules: [~r/^NebulexSQL\.Test\./]
      ],
      name: "NebulexSQL",
      description:
        "A fast, general-purpose SQL cache adapter for Nebulex 3 (via Ecto) supporting PostgreSQL, SQLite, and other Ecto SQL adapters.",
      source_url: @source_url,
      homepage_url: @source_url
    ]
  end

  def cli do
    [preferred_envs: [ci: :test]]
  end

  def application do
    [
      extra_applications: [:logger, :crypto]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:nebulex, "~> 3.1"},
      {:ecto, "~> 3.13"},
      {:ecto_sql, "~> 3.13"},
      {:nimble_options, "~> 1.0"},
      {:telemetry, "~> 1.0"},

      # Optional database drivers
      {:postgrex, "~> 0.19", optional: true},
      {:ecto_sqlite3, "~> 0.18", optional: true},

      # Dev & Test
      {:decorator, "~> 1.4", only: [:dev, :test]},
      {:stream_data, "~> 1.2", only: [:dev, :test]},
      {:benchee, "~> 1.3", only: [:dev, :test]},
      {:ex_doc, "~> 0.37", only: :dev, runtime: false}
    ]
  end

  defp aliases do
    [
      ci: [
        "format --check-formatted",
        "compile --warnings-as-errors",
        "test --cover"
      ]
    ]
  end

  defp package do
    [
      name: "nebulex_sql",
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE CHANGELOG.md),
      links: %{
        "GitHub" => @source_url,
        "HexDocs" => "https://hexdocs.pm/nebulex_sql",
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      canonical: "https://hexdocs.pm/nebulex_sql",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md": [title: "Overview"],
        "CHANGELOG.md": [title: "Changelog"],
        LICENSE: [title: "License"]
      ],
      groups_for_modules: [
        Adapter: [
          Nebulex.Adapters.SQL,
          Nebulex.Adapters.SQL.Entry
        ],
        "Query & Migration": [
          Nebulex.Adapters.SQL.Query,
          Nebulex.Adapters.SQL.Migration,
          Nebulex.Adapters.SQL.GC
        ],
        Extensibility: [
          Nebulex.Adapters.SQL.Codec,
          Nebulex.Adapters.SQL.Codec.Default,
          Nebulex.Adapters.SQL.Compressor,
          Nebulex.Adapters.SQL.Compressor.Zstd,
          Nebulex.Adapters.SQL.Compressor.Zlib,
          Nebulex.Adapters.SQL.Dialect,
          Nebulex.Adapters.SQL.Dialect.Postgres,
          Nebulex.Adapters.SQL.Dialect.SQLite,
          Nebulex.Adapters.SQL.Dialect.Generic
        ]
      ]
    ]
  end
end
