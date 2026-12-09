defmodule Mix.Tasks.SootSegments.InstallTest do
  use ExUnit.Case, async: false

  import Igniter.Test

  # Igniter evaluates the consumer project's `config/config.exs` into
  # the live `Application` env so installer steps can inspect it. That
  # means our "register the consumer resource modules" step leaks
  # `Test.SegmentRow` / `Test.SegmentVersion` into the soot_segments
  # app env for the rest of this test run, which can break any
  # subsequent test that resolves `:soot_segments, :segment_row` (or
  # `:segment_version`) via config. Snapshot the relevant keys before
  # each test and restore on exit.
  setup do
    keys = [
      :segment_row,
      :segment_version
    ]

    snapshot =
      for key <- keys,
          {:ok, value} <- [Application.fetch_env(:soot_segments, key)],
          do: {key, value}

    on_exit(fn ->
      for key <- keys do
        Application.delete_env(:soot_segments, key)
      end

      for {key, value} <- snapshot do
        Application.put_env(:soot_segments, key, value)
      end
    end)

    :ok
  end

  defp setup_project do
    test_project(files: %{})
  end

  describe "info/2" do
    test "exposes the documented option schema" do
      info = Mix.Tasks.SootSegments.Install.info([], nil)
      assert info.group == :soot
      assert info.schema == [yes: :boolean]
      assert info.aliases == [y: :yes]
    end

    # `mix soot.install` hands its whole argv, `--example` included, to
    # every child installer. soot_segments has no example to plant.
    test "tolerates the umbrella's --example flag" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", ["--example", "--yes"])
      |> assert_creates("lib/test/segment_row.ex")
    end
  end

  describe "ash config" do
    test "sets default_string_length_count when the host has not" do
      diff =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])
        |> diff(only: "config/config.exs")

      assert diff =~ "default_string_length_count: :codepoints"
    end

    test "leaves an existing choice alone" do
      config = """
      import Config

      config :ash, default_string_length_count: :graphemes
      """

      diff =
        test_project(files: %{"config/config.exs" => config})
        |> Igniter.compose_task("soot_segments.install", [])
        |> diff(only: "config/config.exs")

      refute diff =~ "codepoints"
    end
  end

  describe "info/2 composes" do
    test "composes ash_postgres.install" do
      info = Mix.Tasks.SootSegments.Install.info([], nil)
      assert info.composes == ["ash_postgres.install"]
    end

    test "has igniter.install fetch ash_postgres first" do
      info = Mix.Tasks.SootSegments.Install.info([], nil)
      assert [{:ash_postgres, _}] = info.installs
    end
  end

  describe "codegen" do
    defp queued_codegen(igniter) do
      for {"ash.codegen", args} <- igniter.tasks, do: args
    end

    test "queues one codegen named after this installer" do
      igniter = Igniter.compose_task(setup_project(), "soot_segments.install", [])
      assert queued_codegen(igniter) == [["install_soot_segments"]]
    end

    test "takes the `initialize` of ash_postgres.install out and stands in for earlier names" do
      igniter =
        setup_project()
        |> Igniter.add_task("ash.codegen", ["initialize_and_install_ash_pki"])
        |> Igniter.compose_task("soot_segments.install", [])

      assert queued_codegen(igniter) == [["install_soot_segments"]]
    end

    test "running it again queues nothing, and leaves what others queued" do
      installed =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])
        |> apply_igniter!()

      assert installed |> Igniter.compose_task("soot_segments.install", []) |> queued_codegen() ==
               []

      assert installed
             |> Igniter.add_task("ash.codegen", ["initialize"])
             |> Igniter.add_task("ash.codegen", ["install_other"])
             |> Igniter.compose_task("soot_segments.install", [])
             |> queued_codegen() == [["install_other"]]
    end

    test "generating resources when a migration already carries the name: a suffix" do
      queued = fn names ->
        files = Map.new(names, &{"priv/repo/migrations/#{&1}.exs", "# migration\n"})

        test_project(files: files)
        |> Igniter.compose_task("soot_segments.install", [])
        |> queued_codegen()
      end

      assert queued.(["20260101000000_install_soot_segments_extensions_1"]) ==
               [["install_soot_segments"]]

      assert queued.(["20260101000001_install_soot_segments"]) == [["install_soot_segments_2"]]

      assert queued.([
               "20260101000001_install_soot_segments",
               "20260201000000_install_soot_segments_2"
             ]) == [["install_soot_segments_3"]]
    end
  end

  describe "domain registration" do
    defp config_after(igniter) do
      igniter
      |> Igniter.compose_task("soot_segments.install", [])
      |> apply_igniter!()
      |> then(&Rewrite.Source.get(&1.rewrite.sources["config/config.exs"], :content))
    end

    test "registers only the app-owned domain, not SootSegments.Domain" do
      config = config_after(setup_project())

      assert config =~ "ash_domains: [Test.SootSegmentsResources]"
      refute config =~ "SootSegments.Domain"
    end

    test "keeps the application's other domains" do
      config =
        test_project(
          files: %{
            "config/config.exs" => """
            import Config

            config :test, ash_domains: [Test.Accounts]
            """
          }
        )
        |> config_after()

      assert config =~ "ash_domains: [Test.Accounts, Test.SootSegmentsResources]"
    end

    test "a re-run removes the SootSegments.Domain an earlier install registered" do
      config =
        test_project(
          files: %{
            "config/config.exs" => """
            import Config

            config :test,
              ash_domains: [SootSegments.Domain, Test.Accounts, Test.SootSegmentsResources]
            """
          }
        )
        |> config_after()

      assert config =~ "ash_domains: [Test.Accounts, Test.SootSegmentsResources]"
      refute config =~ "SootSegments.Domain"
    end

    test "also when SootSegments.Domain was the only entry" do
      config =
        test_project(
          files: %{
            "config/config.exs" => """
            import Config

            config :test, ash_domains: [SootSegments.Domain]
            """
          }
        )
        |> config_after()

      assert config =~ "ash_domains: [Test.SootSegmentsResources]"
    end
  end

  describe "listing domain" do
    @domain_path "lib/test/soot_segments_resources.ex"

    test "generates a host domain that lists the two resources" do
      result =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])
        |> assert_creates(@domain_path)

      content = Rewrite.Source.get(result.rewrite.sources[@domain_path], :content)

      assert content =~ "defmodule Test.SootSegmentsResources"
      assert content =~ "use Ash.Domain, otp_app: :test"
      assert content =~ "resource(Test.SegmentRow)"
      assert content =~ "resource(Test.SegmentVersion)"
    end

    test "adds it to :ash_domains" do
      diff =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])
        |> diff(only: "config/config.exs")

      assert diff =~ "ash_domains: [Test.SootSegmentsResources]"
    end

    test "adds a missing resource to a listing domain that already exists" do
      existing = """
      defmodule Test.SootSegmentsResources do
        use Ash.Domain, otp_app: :test, validate_config_inclusion?: false

        resources do
          resource Test.SegmentRow
        end
      end
      """

      result =
        test_project(files: %{@domain_path => existing})
        |> Igniter.compose_task("soot_segments.install", [])

      content = Rewrite.Source.get(result.rewrite.sources[@domain_path], :content)

      assert content =~ "Test.SegmentVersion"
      assert length(String.split(content, "Test.SegmentRow")) == 2
    end

    test "running twice leaves it unchanged" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_unchanged(@domain_path)
    end
  end

  describe "SAT solver" do
    test "adds simple_sat when the project has no SAT solver" do
      diff =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])
        |> diff(only: "mix.exs")

      assert diff =~ ~s|{:simple_sat, "~> 0.1"}|
    end

    test "leaves a project that already has picosat_elixir alone" do
      mix_exs = """
      defmodule Test.MixProject do
        use Mix.Project

        def project do
          [app: :test, version: "0.1.0", deps: deps()]
        end

        defp deps do
          [{:picosat_elixir, "~> 0.2"}]
        end
      end
      """

      test_project(files: %{"mix.exs" => mix_exs})
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_unchanged("mix.exs")
    end
  end

  describe "formatter" do
    test "imports the :soot_segments formatter rules" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_has_patch(".formatter.exs", """
      + |  import_deps: [:soot_segments]
      """)
    end
  end

  describe "idempotency" do
    test "running twice is a no-op on .formatter.exs" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_unchanged(".formatter.exs")
    end

    test "running twice leaves :ash_domains as it is" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_unchanged("config/config.exs")
    end
  end

  describe "next-steps notice" do
    test "always emits a soot_segments installed notice" do
      igniter =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "soot_segments installed"))
    end

    test "mentions the migrate follow-up and where segments are listed" do
      igniter =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "mix soot_segments.migrate"))
      assert Enum.any?(igniter.notices, &(&1 =~ "config :soot_segments, segments: [...]"))
    end

    test "notice mentions the generated AshPostgres-backed resources" do
      igniter =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "AshPostgres-backed"))
      assert Enum.any?(igniter.notices, &(&1 =~ "SegmentRow"))
      assert Enum.any?(igniter.notices, &(&1 =~ "SegmentVersion"))
    end

    test "notice mentions the codegen it ran and ash.setup" do
      igniter =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "mix ash.codegen install_soot_segments"))
      assert Enum.any?(igniter.notices, &(&1 =~ "mix ash.setup"))
    end
  end

  describe "AshPostgres consumer resources" do
    @segment_row_path "lib/test/segment_row.ex"
    @segment_version_path "lib/test/segment_version.ex"

    defp generated_source(igniter, path) do
      source = igniter.rewrite.sources[path]

      assert source,
             "expected #{inspect(path)} to have been generated, but it was not. " <>
               "Created files: #{inspect(Map.keys(igniter.rewrite.sources))}"

      Rewrite.Source.get(source, :content)
    end

    test "generates the SegmentRow consumer resource module under lib/<app>/" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_creates(@segment_row_path)
    end

    test "generates the SegmentVersion consumer resource module under lib/<app>/" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_creates(@segment_version_path)
    end

    test "SegmentRow module wires AshPostgres + the SootSegments.Resource.SegmentRow extension" do
      result =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      content = generated_source(result, @segment_row_path)

      assert content =~ "defmodule Test.SegmentRow"
      assert content =~ "use Ash.Resource"
      assert content =~ "otp_app: :test"
      assert content =~ "domain: SootSegments.Domain"
      assert content =~ "data_layer: AshPostgres.DataLayer"
      assert content =~ "extensions: [SootSegments.Resource.SegmentRow]"
      assert content =~ ~s|table("segment_rows")|
      assert content =~ "repo(Test.Repo)"
    end

    test "SegmentVersion module wires AshPostgres + the SootSegments.Resource.SegmentVersion extension" do
      result =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      content = generated_source(result, @segment_version_path)

      assert content =~ "defmodule Test.SegmentVersion"
      assert content =~ "use Ash.Resource"
      assert content =~ "otp_app: :test"
      assert content =~ "domain: SootSegments.Domain"
      assert content =~ "data_layer: AshPostgres.DataLayer"
      assert content =~ "extensions: [SootSegments.Resource.SegmentVersion]"
      assert content =~ ~s|table("segment_versions")|
      assert content =~ "repo(Test.Repo)"
    end

    test "both take their policies from the SootSegments.DefaultPolicies fragment" do
      result =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      for path <- [@segment_row_path, @segment_version_path] do
        content = generated_source(result, path)

        assert content =~ "authorizers: [Ash.Policy.Authorizer]",
               "expected authorizer in #{path}"

        assert content =~ "fragments: [SootSegments.DefaultPolicies]",
               "expected the default-policies fragment in #{path}"

        refute content =~ "policies do", "expected no copied policies block in #{path}"
      end
    end

    test "registers Test.SegmentRow in config/config.exs under :soot_segments" do
      result =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      diff = diff(result, only: "config/config.exs")

      assert diff =~ "segment_row: Test.SegmentRow"
    end

    test "registers Test.SegmentVersion in config/config.exs under :soot_segments" do
      result =
        setup_project()
        |> Igniter.compose_task("soot_segments.install", [])

      diff = diff(result, only: "config/config.exs")

      assert diff =~ "segment_version: Test.SegmentVersion"
    end

    test "running the installer twice does not churn lib/test/segment_row.ex" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_unchanged(@segment_row_path)
    end

    test "running the installer twice does not churn lib/test/segment_version.ex" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_unchanged(@segment_version_path)
    end

    test "running the installer twice does not churn config/config.exs" do
      setup_project()
      |> Igniter.compose_task("soot_segments.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_segments.install", [])
      |> assert_unchanged("config/config.exs")
    end
  end
end
