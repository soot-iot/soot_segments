defmodule SootSegments.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/soot-iot/soot_segments"

  def project do
    [
      app: :soot_segments,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      # test/integration holds the generated-app script and the checks it
      # runs inside that app; none of it is an ExUnit test.
      test_ignore_filters: [&String.starts_with?(&1, "test/integration/")],
      start_permanent: Mix.env() == :prod,
      consolidate_protocols: Mix.env() == :prod,
      deps: deps(),
      description: description(),
      package: package(),
      source_url: @source_url,
      docs: docs(),
      aliases: aliases(),
      dialyzer: [
        plt_add_apps: [:mix, :ex_unit],
        plt_core_path: "priv/plts",
        plt_local_path: "priv/plts",
        ignore_warnings: ".dialyzer_ignore.exs",
        list_unused_filters?: true
      ],
      usage_rules: [
        file: "AGENTS.md",
        usage_rules: [:ash, :spark, :igniter, :usage_rules]
      ]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp description do
    "Segment definitions, ClickHouse materialized-view compiler, versioning, backfill helpers."
  end

  defp package do
    [
      licenses: ["MIT"],
      files: ~w(lib .formatter.exs mix.exs README* LICENSE* CHANGELOG*),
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
      extras: ["README.md", "CHANGELOG.md"]
    ]
  end

  defp aliases do
    [
      format: "format --migrate",
      credo: "credo --strict",
      sobelow: "sobelow --config"
    ]
  end

  defp deps do
    [
      {:ash, "~> 3.39"},
      {:spark, "~> 2.7"},
      {:igniter, "~> 0.9", optional: true},
      {:jason, "~> 1.4"},
      # The ClickHouse client `SootSegments.ClickHouse.Migrator` and the
      # tasks that apply SQL use. Optional: rendering SQL needs none.
      {:ch, "~> 0.9", optional: true},

      # Dev / test
      # Only for `AshPki.Credo.NoAuthorizeFalse`, the credo check the
      # soot-iot repos share. Nothing in lib calls into ash_pki.
      {:ash_pki, github: "soot-iot/ash_pki", branch: "main", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev], runtime: false},
      {:mix_audit, "~> 2.1", only: [:dev, :test], runtime: false},
      {:simple_sat, "~> 0.1", only: [:dev, :test]},
      # Never a dependency of the library: `SootSegments.Segment.SourceCheck`
      # reads a host's stream modules only when the host has
      # soot_telemetry. Here it is what that check is tested against and
      # analysed with (dialyzer runs in :dev), and the ClickHouse
      # integration tests build their source tables with its DDL
      # generator and insert through its writer.
      {:soot_telemetry, github: "soot-iot/soot_telemetry", branch: "main", only: [:dev, :test]},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:usage_rules, "~> 1.3", only: [:dev], runtime: false}
    ]
  end
end
