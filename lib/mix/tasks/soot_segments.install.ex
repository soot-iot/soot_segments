defmodule Mix.Tasks.SootSegments.Install.Docs do
  @moduledoc false

  def short_doc do
    "Installs soot_segments: generates AshPostgres-backed SegmentRow + SegmentVersion and the domain that lists them"
  end

  def example do
    "mix igniter.install soot_segments"
  end

  def long_doc do
    """
    #{short_doc()}

    The library's own `SegmentRow` and `SegmentVersion` run on
    `Ash.DataLayer.Ets`, which is empty after every restart. The
    installer sets a project up to keep the registry in Postgres:

      * composes `ash_postgres.install` (the Repo and the
        `:ash_postgres` dep);
      * generates `<App>.SegmentRow` (table `segment_rows`) and
        `<App>.SegmentVersion` (table `segment_versions`) under
        `lib/<app>/`. Each uses the matching
        `SootSegments.Resource.<Name>` extension for its schema and the
        `SootSegments.DefaultPolicies` fragment for its policies. You
        own the files;
      * points `config :soot_segments, segment_row:` /
        `segment_version:` at them, which is what the registry, the
        query helper and the mix tasks read;
      * writes `config :soot_segments, segments: []`, the list of
        segment modules `mix soot_segments.migrate` works on (an
        existing list is kept);
      * generates `<App>.SootSegmentsResources`, a domain that lists the
        two modules. `mix ash.codegen` only writes migrations for
        resources a configured domain lists, and `SootSegments.Domain`
        (which the resources belong to) cannot list modules of your
        application;
      * adds that listing domain, and only it, to `:ash_domains`. The
        library's `SootSegments.Domain` does not belong there (its own
        resources are the ETS-backed defaults the application no
        longer uses); an entry left by an earlier version of this
        installer is removed;
      * adds `:soot_segments` to the formatter's `import_deps`, so
        `segment do … end` blocks format without parentheses;
      * sets `config :ash, default_string_length_count: :codepoints`
        when the host has not chosen a value (Ash needs one to compile
        resources);
      * adds `{:simple_sat, "~> 0.1"}` unless `:picosat_elixir` or
        `:simple_sat` is already a dependency (Ash needs a SAT solver to
        evaluate the resources' policies).

    When it generated resources, the installer finishes by running
    `mix ash.codegen install_soot_segments`, which writes the migration
    for the two tables. (`ash_postgres.install` would call it
    `initialize`, as it does for every installer that composes it, and
    two migrations of one name do not run. Composed by another
    installer that generates resources after this one, the one
    migration carries that installer's name.) If a migration named
    `install_soot_segments` exists already, the name gets a numeric
    suffix (`install_soot_segments_2`).

    Running it again changes nothing and writes no migration. There is
    no router work: segments are server-side rollups. Afterwards run
    `mix ash.setup`, declare segments, list them under
    `config :soot_segments, segments: [...]` (the installer writes the
    empty list) and run `mix soot_segments.migrate`.

    Composed by `mix soot.install`; can also be run standalone.

    ## Example

    ```bash
    #{example()}
    ```

    ## Options

      * `--yes` — answer yes to dependency-fetching prompts.
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.SootSegments.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"
    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    @resources [
      %{
        name: "SegmentRow",
        config_key: :segment_row,
        table: "segment_rows",
        extension: SootSegments.Resource.SegmentRow
      },
      %{
        name: "SegmentVersion",
        config_key: :segment_version,
        table: "segment_versions",
        extension: SootSegments.Resource.SegmentVersion
      }
    ]

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :soot,
        example: __MODULE__.Docs.example(),
        only: nil,
        # Fetched (and its own installer run) before this task's body, so
        # a project that only has `:soot_segments` ends up with the Repo
        # the generated resources name.
        installs: [{:ash_postgres, "~> 2.16"}],
        composes: ["ash_postgres.install"],
        schema: [yes: :boolean],
        defaults: [yes: false],
        aliases: [y: :yes]
      }
    end

    @codegen_name "install_soot_segments"

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      {igniter, generated?} = any_resource_missing?(igniter)

      igniter
      |> Igniter.Project.Formatter.import_dep(:soot_segments)
      |> configure_ash()
      |> compose_ash_postgres()
      |> name_codegen(generated?)
      |> ensure_sat_solver()
      |> generate_consumer_resources()
      |> register_consumer_resources()
      |> configure_segments()
      |> list_consumer_resources()
      |> note_next_steps()
    end

    # Ash >= 3.39 refuses to compile resources unless the host picks how
    # string length is counted. Leaves an existing choice alone.
    defp configure_ash(igniter) do
      Igniter.Project.Config.configure_new(
        igniter,
        "config.exs",
        :ash,
        [:default_string_length_count],
        :codepoints
      )
    end

    # `ash_postgres.install` handles the Repo module, the `:ecto_repos`
    # config, and dev/test/runtime DB URLs. `mix igniter.install
    # soot_segments` fetches `:ash_postgres` first (`installs:` above),
    # so the task is there. Run directly (`mix soot_segments.install`)
    # in a project without `:ash_postgres`, `installs:` is not honoured:
    # the dependency is added and fetched here first. In Igniter's test
    # mode nothing can be fetched; the rest of the installer still runs.
    defp compose_ash_postgres(igniter) do
      yes? = igniter.args.options[:yes] == true
      argv = if yes?, do: ["--yes"], else: []

      cond do
        Mix.Task.get("ash_postgres.install") ->
          Igniter.compose_task(igniter, "ash_postgres.install", argv)

        igniter.assigns[:test_mode?] ->
          igniter

        true ->
          igniter
          |> Igniter.Project.Deps.add_dep({:ash_postgres, "~> 2.16"}, yes?: yes?)
          |> Igniter.apply_and_fetch_dependencies(yes: yes?, error_on_abort?: true)
          |> Igniter.compose_task("ash_postgres.install", argv)
      end
    end

    defp any_resource_missing?(igniter) do
      Enum.reduce(@resources, {igniter, false}, fn spec, {igniter, missing?} ->
        {exists?, igniter} =
          Igniter.Project.Module.module_exists(igniter, consumer_module(igniter, spec.name))

        {igniter, missing? or not exists?}
      end)
    end

    # `ash_postgres.install` queues `mix ash.codegen initialize` every
    # time it is composed, also when the Repo has long been set up. Two
    # installers doing that yield two migrations called `initialize`,
    # and Ecto refuses to run two migrations with one name. So
    # `initialize` is taken out of the queued codegen.
    #
    # `Ash.Igniter.codegen/2` chains the names it is given with `_and_`,
    # which is undone here. One `ash.codegen` run writes one migration
    # holding every pending table, so one name is queued: this
    # installer's when it generated resources in this run (it then
    # stands in for whatever installers composed before it had queued),
    # otherwise the names that were queued are left as they are. A
    # re-run therefore queues nothing. ash_pki, soot_core,
    # soot_telemetry and soot_contracts follow the same rule.
    defp name_codegen(igniter, generated?) do
      {codegen, others} = Enum.split_with(igniter.tasks, &match?({"ash.codegen", [_ | _]}, &1))

      queued =
        codegen
        |> Enum.flat_map(fn {_task, [name | _]} -> String.split(name, "_and_") end)
        |> Enum.reject(&(&1 == "initialize"))
        |> Enum.uniq()

      names = if generated?, do: [unique_codegen_name(igniter, @codegen_name)], else: queued

      case names do
        [] ->
          %{igniter | tasks: others}

        names ->
          Igniter.add_task(%{igniter | tasks: others}, "ash.codegen", [Enum.join(names, "_and_")])
      end
    end

    # A re-run after a generated resource was deleted generates it
    # again, and a second migration with the name of the first does not
    # run either. `base` when no migration of the project carries it
    # yet, otherwise the first of `base_2`, `base_3`, ... that is free.
    defp unique_codegen_name(igniter, base) do
      taken = migration_names(igniter)

      1
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(fn
        1 -> base
        n -> "#{base}_#{n}"
      end)
      |> Enum.find(&(&1 not in taken))
    end

    # The names (file name without timestamp and extension) of the
    # migrations in `priv/<repo>/migrations`. Migrations are written by
    # `mix ash.codegen`, not through Igniter, so outside of Igniter's
    # test mode (where the project is a map of files) they are read
    # from disk.
    defp migration_names(igniter) do
      paths =
        if igniter.assigns[:test_mode?] do
          Map.keys(igniter.assigns[:test_files] || %{})
        else
          Path.wildcard("priv/*/migrations/*.exs")
        end

      for path <- paths,
          [_, name] <- [Regex.run(~r{(?:^|/)priv/[^/]+/migrations/\d+_(.+)\.exs$}, path)],
          do: name
    end

    defp generate_consumer_resources(igniter) do
      Enum.reduce(@resources, igniter, &generate_consumer_resource/2)
    end

    defp generate_consumer_resource(spec, igniter) do
      module = consumer_module(igniter, spec.name)
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, module)

      if exists? do
        igniter
      else
        repo = Igniter.Project.Module.module_name(igniter, "Repo")
        body = consumer_module_body(igniter, spec, repo)
        Igniter.Project.Module.create_module(igniter, module, body)
      end
    end

    defp register_consumer_resources(igniter) do
      Enum.reduce(@resources, igniter, &register_consumer_resource/2)
    end

    defp register_consumer_resource(spec, igniter) do
      module = consumer_module(igniter, spec.name)

      Igniter.Project.Config.configure(
        igniter,
        "config.exs",
        :soot_segments,
        [spec.config_key],
        module
      )
    end

    # `config :soot_segments, segments: []`: where the application
    # lists its segment modules for `mix soot_segments.migrate`. An
    # existing list is left alone.
    defp configure_segments(igniter) do
      Igniter.Project.Config.configure_new(igniter, "config.exs", :soot_segments, [:segments], [])
    end

    # Ash evaluates policies with a SAT solver and ships none. Without
    # one every call on the generated resources raises "No SAT solver
    # available". Leaves an existing choice (either solver) alone.
    defp ensure_sat_solver(igniter) do
      if Igniter.Project.Deps.has_dep?(igniter, :picosat_elixir) or
           Igniter.Project.Deps.has_dep?(igniter, :simple_sat) do
        igniter
      else
        igniter
        |> Igniter.Project.Deps.add_dep({:simple_sat, "~> 0.1"})
        |> fetch_dependencies()
      end
    end

    # A dependency that is only written to mix.exs leaves the project
    # unable to run any mix task until someone runs `mix deps.get`.
    # (Igniter's test mode has no project on disk to fetch into.)
    defp fetch_dependencies(%{assigns: %{test_mode?: true}} = igniter), do: igniter

    defp fetch_dependencies(igniter) do
      Igniter.apply_and_fetch_dependencies(igniter,
        yes: igniter.args.options[:yes] || false,
        error_on_abort?: true
      )
    end

    # The generated resources belong to `SootSegments.Domain`, which
    # accepts them (`allow_unregistered? true`) but cannot list modules
    # of the host application, and `mix ash.codegen` only writes
    # migrations for resources that some configured domain lists. This
    # host-owned domain exists to list them, and it is the only one
    # this installer puts into `:ash_domains` (as ash_pki, soot_core,
    # soot_telemetry and soot_contracts do with theirs).
    # `SootSegments.Domain` stays out: it lists the library's ETS-backed
    # default resources, which the application has just replaced. An
    # entry written by an earlier version of this installer is removed.
    defp list_consumer_resources(igniter) do
      domain = Igniter.Project.Module.module_name(igniter, "SootSegmentsResources")
      resources = Enum.map(@resources, &consumer_module(igniter, &1.name))
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, domain)

      igniter =
        if exists? do
          Enum.reduce(resources, igniter, &add_resource_reference(&2, domain, &1))
        else
          Igniter.Project.Module.create_module(
            igniter,
            domain,
            listing_domain_body(igniter, resources)
          )
        end

      Igniter.Project.Config.configure(
        igniter,
        "config.exs",
        otp_app(igniter),
        [:ash_domains],
        [domain],
        updater: fn list ->
          with {:ok, list} <- Igniter.Code.List.append_new_to_list(list, domain) do
            Igniter.Code.List.remove_from_list(
              list,
              &Igniter.Code.Common.nodes_equal?(&1, SootSegments.Domain)
            )
          end
        end
      )
    end

    # Adds `resource <module>` to the domain's `resources` block unless
    # it is already there.
    defp add_resource_reference(igniter, domain, resource) do
      Igniter.Project.Module.find_and_update_module!(igniter, domain, fn zipper ->
        {:ok, reference_resource(zipper, resource)}
      end)
    end

    defp reference_resource(zipper, resource) do
      alias Igniter.Code.{Common, Function}

      with {:ok, block} <- Function.move_to_function_call_in_current_scope(zipper, :resources, 1),
           {:ok, block} <- Common.move_to_do_block(block) do
        if listed?(block, resource) do
          zipper
        else
          Common.add_code(block, "resource #{inspect(resource)}")
        end
      else
        :error ->
          Common.add_code(zipper, """
          resources do
            resource #{inspect(resource)}
          end
          """)
      end
    end

    defp listed?(resources_block, resource) do
      match?(
        {:ok, _},
        Igniter.Code.Function.move_to_function_call_in_current_scope(
          resources_block,
          :resource,
          [1, 2],
          &Igniter.Code.Function.argument_equals?(&1, 0, resource)
        )
      )
    end

    defp listing_domain_body(igniter, resources) do
      """
      @moduledoc \"\"\"
      Lists the Postgres-backed resources `mix soot_segments.install`
      generated, so that `mix ash.codegen` writes migrations for them.

      The resources themselves belong to `SootSegments.Domain` and are
      called through it. Generated by `mix soot_segments.install`; you
      own this file.
      \"\"\"

      use Ash.Domain, otp_app: :#{otp_app(igniter)}, validate_config_inclusion?: false

      resources do
      #{Enum.map_join(resources, "\n", &"  resource #{inspect(&1)}")}
      end
      """
    end

    defp consumer_module(igniter, name) do
      Igniter.Project.Module.module_name(igniter, name)
    end

    defp consumer_module_body(igniter, spec, repo) do
      module = consumer_module(igniter, spec.name)

      """
      @moduledoc \"\"\"
      AshPostgres-backed `#{spec.name}` resource generated by
      `mix soot_segments.install`. Operators own this file — edit the
      `postgres do … end` block, add domain-specific actions, etc. as
      needed. The schema (attributes, identities, lifecycle actions)
      comes from the `#{inspect(spec.extension)}` extension and the
      policies from the `SootSegments.DefaultPolicies` fragment; see its
      docs for how to add to or replace them. Registered via
      `config :soot_segments, #{spec.config_key}: #{inspect(module)}`.
      \"\"\"

      use Ash.Resource,
        otp_app: :#{otp_app(igniter)},
        domain: SootSegments.Domain,
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [#{inspect(spec.extension)}],
        fragments: [SootSegments.DefaultPolicies]

      postgres do
        table "#{spec.table}"
        repo #{inspect(repo)}
      end
      """
    end

    defp otp_app(igniter), do: Igniter.Project.Application.app_name(igniter)

    defp note_next_steps(igniter) do
      Igniter.add_notice(igniter, """
      soot_segments installed.

      Generated `lib/<app>/segment_row.ex` and
      `lib/<app>/segment_version.ex`: AshPostgres-backed `SegmentRow`
      and `SegmentVersion` resources, registered in `config/config.exs`
      under `:soot_segments, segment_row:` / `segment_version:` and
      listed in the new `<App>.SootSegmentsResources` domain so
      `mix ash.codegen` sees them. You own these files.

      `<App>.SootSegmentsResources` is in `:ash_domains`
      (`SootSegments.Domain` is not, and was removed if an earlier
      install had put it there). The Repo module and the `:ash_postgres` dep were
      wired by the composed `ash_postgres.install`. `:simple_sat` was
      added unless a SAT solver was already a dependency (Ash needs one
      to evaluate policies).

      When it generated the resources, the installer runs
      `mix ash.codegen #{@codegen_name}`, which writes the migration
      for their tables.

      Next steps:

        mix ash.setup              # create the database, run the migration
        mix soot_segments.migrate  # create the declared segments in ClickHouse

      Declare a segment (`use SootSegments.Segment.Definition`) and add
      its module to `config :soot_segments, segments: [...]` in
      config/config.exs; that list is what `mix soot_segments.migrate`
      works on.
      """)
    end
  end
else
  defmodule Mix.Tasks.SootSegments.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"
    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    def run(_argv) do
      Mix.shell().error("""
      The task `soot_segments.install` requires igniter. Add
      `{:igniter, "~> 0.9"}` to your project deps and try again, or
      invoke via:

          mix igniter.install soot_segments

      For more information, see https://hexdocs.pm/igniter
      """)

      exit({:shutdown, 1})
    end
  end
end
