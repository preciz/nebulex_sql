defmodule NebulexEcto.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/preciz/nebulex_ecto"

  def project do
    [
      app: :nebulex_ecto,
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
        ignore_modules: [~r/^NebulexEcto\.Test\./]
      ],
      name: "NebulexEcto",
      description:
        "A fast, general-purpose Ecto cache adapter for Nebulex 3 supporting PostgreSQL, SQLite, and other Ecto SQL adapters.",
      source_url: @source_url,
      homepage_url: @source_url
    ]
  end

  def cli do
    [preferred_envs: [ci: :test]]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:nebulex, "~> 3.1"},
      {:ecto, "~> 3.12"},
      {:ecto_sql, "~> 3.12"},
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
      name: "nebulex_ecto",
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE CHANGELOG.md),
      links: %{
        "GitHub" => @source_url,
        "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md"
      }
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      source_url: @source_url,
      extras: [
        "README.md": [title: "Overview"],
        "CHANGELOG.md": [title: "Changelog"],
        LICENSE: [title: "License"]
      ],
      groups_for_modules: [
        Adapter: [
          Nebulex.Adapters.Ecto,
          Nebulex.Adapters.Ecto.Entry
        ],
        "Query & Migration": [
          Nebulex.Adapters.Ecto.Query,
          Nebulex.Adapters.Ecto.Migration,
          Nebulex.Adapters.Ecto.GC
        ],
        Extensibility: [
          Nebulex.Adapters.Ecto.Codec,
          Nebulex.Adapters.Ecto.Codec.Default,
          Nebulex.Adapters.Ecto.Dialect,
          Nebulex.Adapters.Ecto.Dialect.Postgres,
          Nebulex.Adapters.Ecto.Dialect.SQLite,
          Nebulex.Adapters.Ecto.Dialect.Generic
        ]
      ]
    ]
  end
end
