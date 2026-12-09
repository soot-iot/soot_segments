defmodule SootSegments.ClickHouse.Migrator do
  @moduledoc """
  Brings ClickHouse in line with the application's segments: registers
  each one, creates what is missing, drops the views of paused and
  retired segments, and rolls the rows already in the source table up
  into a newly created segment.

      SootSegments.ClickHouse.Migrator.migrate()

  or, from a checkout, `mix soot_segments.migrate`. Both work on the
  modules listed under `config :soot_segments, segments: [...]` unless
  given others. In a release:

      bin/my_app eval "SootSegments.ClickHouse.Migrator.migrate!()"

  Needs the `:ch` package (`{:ch, "~> 0.9"}`; an application that has
  `soot_telemetry` has it already).

  ## What it does per segment

  The segment is registered first (`SootSegments.Registry.register/1`),
  which decides the version and so the name of the target table. Then
  the migrator looks at what exists in ClickHouse (`system.tables`) and,
  following the segment's stored status:

  | Status | Found in ClickHouse | Done | `action` |
  | --- | --- | --- | --- |
  | `:active` | no target table | `CREATE TABLE`, `CREATE MATERIALIZED VIEW`, backfill (below) | `:create` |
  | `:active` | table, no view (resumed after a pause) | `CREATE MATERIALIZED VIEW` | `:create_view` |
  | `:active` | table and view | nothing | `:none` |
  | `:paused` | no target table | `CREATE TABLE` | `:create` |
  | `:paused` | view | `DROP VIEW` | `:drop_view` |
  | `:retired` | any version's view | `DROP VIEW` for each | `:drop_view` |

  A target table that keeps no deduplication log gets one
  (`ALTER TABLE ... MODIFY SETTING`, `action: :alter`; see
  `SootSegments.ClickHouse.DDL.dedup_setting/0`).

  Every decision is made from what is there, so running it again does
  nothing. A changed definition is a new version: its table and view
  are created next to the old ones, which keep collecting until they
  are dropped (`drop_old_views: true` drops the views of the versions
  that are no longer current; tables are never dropped).

  A missing source table is an error for that segment
  (`{:source_missing, table}`): create it first, with
  `mix soot_telemetry.migrate` for a `soot_telemetry` stream.

  ## Backfill of a new segment

  A materialized view only sees rows inserted after it exists. When the
  migrator creates a view (a new segment, or a new version of one) it
  also rolls up what the source table held before, once, so that the
  segment answers for all of the source.

  Doing that without a gap and without counting a row twice needs the
  exact set of rows the view did not see. A time bound on `ts` does not
  give it: devices upload batches of older samples, so rows with an
  early `ts` keep arriving after the view exists. The migrator bounds
  the backfill by the source table's parts instead. A non-replicated
  `MergeTree` table numbers every inserted part in the order they are
  committed, and merges keep those numbers:

    1. read the highest block number in the source, `B`;
    2. create the view;
    3. wait until every `INSERT` that began before the view existed has
       finished (`system.processes`), then read the highest block
       number again;
    4. if it is still `B`, nothing was inserted while the view was
       being created: every part up to `B` predates the view and every
       later one was inserted through it. Parts up to `B` are rolled up
       (`INSERT INTO target SELECT ... WHERE <part's block> <= B`);
    5. if it moved, some `INSERT` overlapped the creation and it cannot
       be told whether the view saw it. The view is dropped, the new
       (still unused) target emptied, and the steps are repeated, up to
       `:attempts` times.

  The result's `:backfill` says how it went:

    * `%{status: :exact, rows: n, boundary: b}`: the segment covers
      every row of the source exactly once (`n` rows were in the parts
      that were rolled up, before the segment's filter);
    * `%{status: :inexact, reason: reason, ...}`: it could not be shown
      to be exact. `reason` is one of
        * `{:inserts_during_creation, rows}`: on the last attempt there
          were still inserts overlapping the creation of the view. The
          parts up to `B` were rolled up; of the `rows` rows inserted
          in that window, those whose `INSERT` began before the view
          existed are missing from the segment. None is counted twice.
        * `{:inserts_still_running, count}`: an `INSERT` that began
          before the view existed had not finished after
          `:drain_timeout`. Its rows are missing from the segment.
        * `{:merge_across_boundary, rows}`: a merge joined parts from
          both sides of `B` before the backfill finished. If it did so
          before the backfill began to read, the older rows in the
          merged part (at most `rows`) are missing.
    * `%{status: :skipped, reason: {:engine, engine}}`: the source is
      not a non-replicated `MergeTree` table (a replicated or shared
      engine allocates block numbers before a part is committed, a
      view or `Distributed` table has no parts), so no boundary can be
      drawn. The view is created and collects from now on; history is
      for `mix soot_segments.backfill` with a `ts` window.
    * `%{status: :skipped, reason: :disabled}`: `backfill: false`.

  What stays outside even an `:exact` backfill:

    * rows a retried batch brings. `soot_telemetry` gives every batch
      an `insert_deduplication_token`; a batch it sends twice (the
      first insert succeeded, the backend did not get to record that)
      is dropped by the source table. If the first insert was before
      the view and the second after, the view still rolls it up, and
      so does the backfill: that batch is counted twice. (When both
      inserts are after the view, the target table's own deduplication
      log drops the second.)
    * the migrator has to see the writer's queries in
      `system.processes`: connect as the same user, or one with
      `SHOW PROCESSLIST`. It also only sees one server.
    * asynchronous inserts (`async_insert`) and `Buffer` tables reach
      the table when the server flushes them, not when the client's
      query runs. A flush that is under way while the view is created
      need not show in `system.processes`, so it is not waited for.
      `soot_telemetry` inserts synchronously.

  A view that is created again for an existing table (a resumed
  segment) is not backfilled: the rows inserted while it was gone are
  mixed into parts with older ones, so there is no boundary to use.
  `mix soot_segments.backfill --from ... --until ...` fills such a gap
  by `ts`.

  ## Options

    * `:conn` — a `Ch` connection or pool. Without it one is opened for
      the call from `config :soot_segments, clickhouse: [...]` (options
      of `Ch.start_link/1`), or else with the settings of
      `SootTelemetry.Writer.ClickHouse`.
    * `:database` — qualify every name with this database. Default: the
      connection's database.
    * `:dry_run` — register nothing, run nothing; the results carry the
      statements that would run. A missing source table is then not an
      error but a line in the result's `:notes`.
    * `:backfill` — `false` to create views without rolling up history.
      Default `true`.
    * `:source_tables` — `%{segment_name => table}` for segments whose
      source is not `telemetry_<source_stream>`.
    * `:drop_old_views` — also drop the views of versions that are no
      longer current. Default `false`.
    * `:attempts` — how often creating a view is tried for a quiet
      moment. Default 5.
    * `:drain_timeout` — how long to wait for inserts that began before
      the view, in milliseconds. Default 30 000.
  """

  alias SootSegments.ClickHouse.{DDL, SQL}
  alias SootSegments.Registry
  alias SootSegments.Segment.Info

  @compile {:no_warn_undefined, [Ch, SootTelemetry.Writer.ClickHouse]}

  @typedoc "How the backfill of a newly created view went; see the module doc."
  @type backfill :: %{
          required(:status) => :exact | :inexact | :skipped,
          optional(:rows) => non_neg_integer(),
          optional(:boundary) => non_neg_integer(),
          optional(:attempts) => pos_integer(),
          optional(:reason) => term()
        }

  @typedoc "What happened, or with `dry_run: true` would happen, for one segment."
  @type result :: %{
          module: module(),
          segment: atom(),
          status: :active | :paused | :retired | nil,
          version: pos_integer() | nil,
          target: String.t() | nil,
          source: String.t(),
          action: :create | :create_view | :drop_view | :alter | :none | :error,
          statements: [String.t()],
          backfill: backfill() | nil,
          old_views: [String.t()],
          notes: [String.t()],
          error: term()
        }

  @doc """
  Migrate `modules` (default: `SootSegments.segments/0`).

  `{:ok, results}` when every segment is in place, `{:error, results}`
  when at least one is not (its result has `action: :error`), and
  `{:error, {:unreachable, message}}` when ClickHouse does not answer.
  """
  @spec migrate([module()] | nil, keyword()) ::
          {:ok, [result()]} | {:error, [result()]} | {:error, {:unreachable, String.t()}}
  def migrate(modules \\ nil, opts \\ []) do
    modules = modules || SootSegments.segments()

    with_conn(opts, fn conn ->
      results = Enum.map(modules, &migrate_segment(conn, &1, opts))
      if Enum.any?(results, &(&1.action == :error)), do: {:error, results}, else: {:ok, results}
    end)
  end

  @doc "Like `migrate/2`, raising when a segment could not be migrated."
  @spec migrate!([module()] | nil, keyword()) :: [result()]
  def migrate!(modules \\ nil, opts \\ []) do
    case migrate(modules, opts) do
      {:ok, results} ->
        results

      {:error, {:unreachable, message}} ->
        raise "soot_segments: " <> message

      {:error, results} ->
        failed = Enum.filter(results, &(&1.action == :error))

        raise "soot_segments: could not migrate " <>
                Enum.map_join(failed, "; ", &"#{inspect(&1.module)}: #{describe_error(&1.error)}")
    end
  end

  @doc """
  Run a `ts`-bounded backfill of `module`'s current target table:
  `SootSegments.ClickHouse.DDL.backfill_sql/3` with `:from` and
  `:until`. This counts every source row in the window, whether or not
  the view has rolled it up already; it is for a window the view did
  not cover (the time a segment was paused).

  Options: `:from`, `:until`, and `:conn`, `:database`, `:dry_run`,
  `:source_tables` as for `migrate/2`. Returns the statement.
  """
  @spec backfill(module(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def backfill(module, opts \\ []) do
    with_conn(opts, &window_backfill(&1, module, opts))
  end

  defp window_backfill(conn, module, opts) do
    database = Keyword.get(opts, :database)
    source = source_table(module, opts)

    with {:ok, %{target: target}} <- preview_unless_retired(module),
         {:ok, objects} <- objects(conn, database, [source, target]),
         :ok <- present(objects, source, {:source_missing, qualify(source, database)}),
         :ok <- present(objects, target, {:target_missing, qualify(target, database)}),
         statement =
           DDL.backfill_sql(module, opts[:from],
             target: target,
             source_table: source,
             database: database,
             until: opts[:until]
           ),
         :ok <- run(conn, [statement], opts) do
      {:ok, statement}
    end
  end

  defp preview_unless_retired(module) do
    case Registry.preview(module) do
      {:ok, %{status: :retired}} -> {:error, :segment_retired}
      other -> other
    end
  end

  @doc "A one-line description of a result's `:error`."
  @spec describe_error(term()) :: String.t()
  def describe_error({:source_missing, table}),
    do:
      "the source table #{table} does not exist. Create it first " <>
        "(`mix soot_telemetry.migrate` for a soot_telemetry stream)"

  def describe_error({:target_missing, table}),
    do: "the segment's table #{table} does not exist. Run `mix soot_segments.migrate` first"

  def describe_error({:source_mismatch, stream, messages}),
    do: "does not fit its source stream #{inspect(stream)}: " <> Enum.join(messages, "; ")

  def describe_error(:segment_retired), do: "the segment is retired"

  def describe_error(:cannot_reuse_retired_version),
    do: "this definition matches a retired version of the segment"

  def describe_error({:unreachable, message}), do: message
  def describe_error({:clickhouse, %{__exception__: true} = e}), do: Exception.message(e)
  def describe_error(other), do: inspect(other)

  @doc """
  What a result's `:backfill` means, in a sentence or two. `nil` for a
  result without one.
  """
  @spec describe_backfill(result()) :: String.t() | nil
  def describe_backfill(%{backfill: nil}), do: nil

  def describe_backfill(%{backfill: %{status: :exact, rows: 0}, source: source}),
    do: "#{source} was empty when the view was created: nothing to backfill"

  def describe_backfill(%{backfill: %{status: :exact, rows: rows}, source: source}),
    do:
      "backfilled the #{rows} rows that were in #{source} before the view (exact: " <>
        "every source row is rolled up once)"

  def describe_backfill(%{backfill: %{status: :skipped, reason: :disabled}}),
    do: "not backfilled (--no-backfill): the segment covers rows inserted from now on"

  def describe_backfill(%{backfill: %{status: :skipped, reason: {:engine, engine}}} = result),
    do:
      "not backfilled: #{result.source} is a #{engine} table, and the rows that predate the " <>
        "view can only be told apart on a non-replicated MergeTree table. The segment covers " <>
        "rows inserted from now on; `mix soot_segments.backfill --until <time>` adds older " <>
        "ones by `ts`"

  def describe_backfill(%{backfill: %{status: :inexact, rows: rows, reason: reason}} = result) do
    "backfilled #{rows} rows from #{result.source}, NOT known to be exact: " <>
      case reason do
        {:inserts_during_creation, window} ->
          "rows kept arriving while the view was being created " <>
            "(#{result.backfill.attempts} attempts). Of the #{window} rows inserted in that " <>
            "window, those whose INSERT began before the view existed are missing from the " <>
            "segment; no row is counted twice"

        {:inserts_still_running, count} ->
          "#{count} INSERT(s) that began before the view existed had not finished; " <>
            "their rows are missing from the segment"

        {:merge_across_boundary, straddling} ->
          "a merge joined source parts from before and after the view while the backfill " <>
            "ran. If that was before it began to read, up to #{straddling} older rows are " <>
            "missing from the segment; no row is counted twice"
      end
  end

  # ─── one segment ───────────────────────────────────────────────────────

  defp migrate_segment(conn, module, opts) do
    source = source_table(module, opts)
    database = Keyword.get(opts, :database)

    result = %{
      module: module,
      segment: Info.name(module),
      status: nil,
      version: nil,
      target: nil,
      source: qualify(source, database),
      action: :none,
      statements: [],
      backfill: nil,
      old_views: [],
      notes: [],
      error: nil
    }

    with {:ok, registered} <- resolve(module, opts),
         result = %{
           result
           | status: registered.status,
             version: registered.version,
             target: qualify(registered.target, database)
         },
         {:ok, objects} <-
           objects(conn, database, [source | names(registered.targets ++ [registered.target])]) do
      ctx = %{
        conn: conn,
        module: module,
        source: source,
        database: database,
        opts: opts,
        objects: objects,
        target: registered.target,
        targets: registered.targets
      }

      case apply_status(registered.status, ctx) do
        {:ok, outcome} -> finish(Map.merge(result, outcome), ctx)
        {:error, reason} -> %{result | action: :error, error: reason}
      end
    else
      {:error, reason} -> %{result | action: :error, error: reason}
    end
  end

  # With `dry_run` nothing is written to the registry either: the
  # version a changed definition would get is worked out from what is
  # stored.
  defp resolve(module, opts) do
    with {:ok, preview} <- Registry.preview(module) do
      settled? =
        preview.status == :retired or preview.registered? or Keyword.get(opts, :dry_run, false)

      if settled?, do: {:ok, preview}, else: register(module)
    end
  end

  defp register(module) do
    with {:ok, _} <- Registry.register(module), do: Registry.preview(module)
  end

  defp names(targets), do: Enum.flat_map(Enum.uniq(targets), &[&1, &1 <> "_mv"])

  # ─── by status ─────────────────────────────────────────────────────────

  defp apply_status(:retired, ctx) do
    drop_views(ctx, ctx.targets)
  end

  defp apply_status(:paused, ctx) do
    table? = Map.has_key?(ctx.objects, ctx.target)

    create =
      if table?, do: [], else: [DDL.create_table(ctx.module, ctx.target, ctx.database)]

    with :ok <- run(ctx.conn, create, ctx.opts),
         {:ok, dropped} <- drop_views(ctx, [ctx.target]) do
      action = if table?, do: dropped.action, else: :create
      {:ok, %{action: action, statements: create ++ dropped.statements}}
    end
  end

  defp apply_status(:active, ctx) do
    table? = Map.has_key?(ctx.objects, ctx.target)
    view? = Map.has_key?(ctx.objects, ctx.target <> "_mv")

    cond do
      not Map.has_key?(ctx.objects, ctx.source) ->
        source_missing(ctx)

      not table? ->
        create(ctx)

      not view? ->
        statements = [create_mv(ctx)]
        with :ok <- run(ctx.conn, statements, ctx.opts), do: {:ok, view_created(statements)}

      true ->
        dedup_log(ctx)
    end
  end

  # A dry run still shows what the segment needs, since a dry run of
  # what creates the source table has not created it either.
  defp source_missing(ctx) do
    error = {:source_missing, qualify(ctx.source, ctx.database)}

    if Keyword.get(ctx.opts, :dry_run, false) do
      statements = [
        DDL.create_table(ctx.module, ctx.target, ctx.database),
        create_mv(ctx),
        backfill_sql(ctx, "<highest block before the view>")
      ]

      {:ok, Map.put(created(statements, nil), :notes, [describe_error(error)])}
    else
      {:error, error}
    end
  end

  defp view_created(statements), do: %{action: :create_view, statements: statements}

  defp drop_views(ctx, targets) do
    statements =
      for target <- targets,
          Map.has_key?(ctx.objects, target <> "_mv"),
          do: DDL.drop_mv(target, ctx.database)

    with :ok <- run(ctx.conn, statements, ctx.opts) do
      {:ok, %{action: if(statements == [], do: :none, else: :drop_view), statements: statements}}
    end
  end

  # An existing target table created before the tables carried the
  # setting (or by hand without it).
  defp dedup_log(ctx) do
    %{engine: engine, create_query: create_query} = Map.fetch!(ctx.objects, ctx.target)

    statements =
      if engine == "AggregatingMergeTree" and
           not String.contains?(create_query, DDL.dedup_setting()) do
        [
          "ALTER TABLE #{qualify(ctx.target, ctx.database)} MODIFY SETTING " <>
            "#{DDL.dedup_setting()} = #{DDL.dedup_window()};"
        ]
      else
        []
      end

    with :ok <- run(ctx.conn, statements, ctx.opts) do
      {:ok, %{action: if(statements == [], do: :none, else: :alter), statements: statements}}
    end
  end

  # After the segment itself: the views of versions that are no longer
  # current, reported always and dropped on request.
  defp finish(%{status: :retired} = result, _ctx), do: result

  defp finish(result, ctx) do
    old =
      for target <- ctx.targets,
          target != ctx.target,
          Map.has_key?(ctx.objects, target <> "_mv"),
          do: target

    cond do
      old == [] ->
        result

      Keyword.get(ctx.opts, :drop_old_views, false) ->
        drop_old_views(result, ctx, old)

      true ->
        %{result | old_views: Enum.map(old, &qualify(&1 <> "_mv", ctx.database))}
    end
  end

  defp drop_old_views(result, ctx, old) do
    statements = Enum.map(old, &DDL.drop_mv(&1, ctx.database))

    case run(ctx.conn, statements, ctx.opts) do
      :ok ->
        action = if result.action == :none, do: :drop_view, else: result.action
        %{result | action: action, statements: result.statements ++ statements}

      {:error, reason} ->
        %{result | action: :error, error: reason}
    end
  end

  # ─── creating a segment, with its backfill ─────────────────────────────

  defp create(ctx) do
    table = DDL.create_table(ctx.module, ctx.target, ctx.database)
    view = create_mv(ctx)
    engine = Map.fetch!(ctx.objects, ctx.source).engine

    cond do
      Keyword.get(ctx.opts, :backfill, true) == false ->
        with :ok <- run(ctx.conn, [table, view], ctx.opts) do
          {:ok, created([table, view], %{status: :skipped, reason: :disabled})}
        end

      not plain_merge_tree?(engine) ->
        with :ok <- run(ctx.conn, [table, view], ctx.opts) do
          {:ok, created([table, view], %{status: :skipped, reason: {:engine, engine}})}
        end

      Keyword.get(ctx.opts, :dry_run, false) ->
        {:ok, created([table, view, backfill_sql(ctx, "<highest block before the view>")], nil)}

      true ->
        with :ok <- run(ctx.conn, [table], ctx.opts),
             {:ok, statements, backfill} <- create_view_and_backfill(ctx, view, 1) do
          comment(ctx, backfill)
          {:ok, created([table | statements], backfill)}
        end
    end
  end

  defp created(statements, backfill),
    do: %{action: :create, statements: statements, backfill: backfill}

  defp create_mv(ctx), do: DDL.create_mv(ctx.module, ctx.target, ctx.source, ctx.database)

  defp backfill_sql(ctx, boundary) do
    DDL.backfill_sql(ctx.module, nil,
      target: ctx.target,
      source_table: ctx.source,
      database: ctx.database,
      max_block: boundary
    )
  end

  defp plain_merge_tree?(engine) do
    String.ends_with?(engine, "MergeTree") and
      not String.starts_with?(engine, ["Replicated", "Shared"])
  end

  # The numbered steps of the module doc.
  defp create_view_and_backfill(ctx, view, attempt) do
    with {:ok, before} <- boundary(ctx),
         :ok <- run(ctx.conn, [view], ctx.opts),
         {:ok, drained} <- drain(ctx),
         {:ok, later} <- boundary(ctx),
         {:ok, straddling} <- straddling(ctx, before) do
      state = %{view: view, attempt: attempt, boundary: before}

      cond do
        drained == :ok and later == before and straddling == 0 ->
          roll_up(ctx, state, nil)

        drained == :ok and attempt < attempts(ctx) ->
          again(ctx, state)

        true ->
          roll_up_anyway(ctx, state, drained, later)
      end
    end
  end

  defp attempts(ctx), do: Keyword.get(ctx.opts, :attempts, 5)

  defp again(ctx, state) do
    with :ok <- undo_view(ctx) do
      Process.sleep(state.attempt * 50)
      create_view_and_backfill(ctx, state.view, state.attempt + 1)
    end
  end

  # Out of attempts, or an INSERT from before the view that does not
  # end: the view stays, what is known to predate it is rolled up, and
  # the result says what may be missing.
  defp roll_up_anyway(ctx, state, {:running, count}, _later),
    do: roll_up(ctx, state, {:inserts_still_running, count})

  defp roll_up_anyway(ctx, state, :ok, later) do
    with {:ok, window} <- window_rows(ctx, state.boundary, later) do
      roll_up(ctx, state, {:inserts_during_creation, window})
    end
  end

  defp roll_up(ctx, %{boundary: boundary} = state, reason) do
    statements = if boundary == 0, do: [], else: [backfill_sql(ctx, boundary)]

    with :ok <- run(ctx.conn, statements, Keyword.put(ctx.opts, :timeout, :infinity)),
         {:ok, straddling} <- straddling(ctx, boundary),
         {:ok, rows} <- rows_up_to(ctx, boundary) do
      backfill = %{status: :exact, rows: rows, boundary: boundary, attempts: state.attempt}
      statements = [state.view | statements]

      cond do
        reason ->
          {:ok, statements, inexact(backfill, reason)}

        straddling == 0 ->
          {:ok, statements, backfill}

        state.attempt < attempts(ctx) ->
          again(ctx, state)

        true ->
          {:ok, statements, inexact(backfill, {:merge_across_boundary, straddling})}
      end
    end
  end

  defp inexact(backfill, reason), do: Map.merge(backfill, %{status: :inexact, reason: reason})

  # Back to an empty target without a view. Only ever called for a
  # target this run created. Inserts that began while the view existed
  # may still be writing to it, so they are waited for before it is
  # emptied.
  defp undo_view(ctx) do
    with :ok <- run(ctx.conn, [DDL.drop_mv(ctx.target, ctx.database)], ctx.opts),
         {:ok, _} <- drain(ctx) do
      run(ctx.conn, ["TRUNCATE TABLE #{qualify(ctx.target, ctx.database)}"], ctx.opts)
    end
  end

  # The highest block number any part of the source carries.
  defp boundary(ctx) do
    with {:ok, [[max]]} <-
           query(
             ctx.conn,
             "SELECT max(max_block_number) FROM system.parts WHERE #{in_source()}",
             source_params(ctx)
           ) do
      {:ok, max}
    end
  end

  # Rows in active parts that hold blocks from both sides of `boundary`.
  defp straddling(ctx, boundary) do
    with {:ok, [[rows]]} <-
           query(
             ctx.conn,
             "SELECT sum(rows) FROM system.parts WHERE #{in_source()} AND active " <>
               "AND min_block_number <= {boundary:Int64} AND max_block_number > {boundary:Int64}",
             Map.put(source_params(ctx), "boundary", boundary)
           ) do
      {:ok, rows}
    end
  end

  defp rows_up_to(ctx, boundary) do
    with {:ok, [[rows]]} <-
           query(
             ctx.conn,
             "SELECT sum(rows) FROM system.parts WHERE #{in_source()} AND active " <>
               "AND max_block_number <= {boundary:Int64}",
             Map.put(source_params(ctx), "boundary", boundary)
           ) do
      {:ok, rows}
    end
  end

  defp window_rows(ctx, before, later) do
    with {:ok, [[rows]]} <-
           query(
             ctx.conn,
             "SELECT sum(rows) FROM system.parts WHERE #{in_source()} AND active " <>
               "AND max_block_number > {before:Int64} AND min_block_number <= {later:Int64}",
             ctx |> source_params() |> Map.merge(%{"before" => before, "later" => later})
           ) do
      {:ok, rows}
    end
  end

  # Waits until no INSERT that was already running at the time of the
  # call is still running. Every statement of this module has returned
  # by then, so whatever it changed (a view created or dropped) is in
  # place for every INSERT that begins later.
  defp drain(ctx) do
    with {:ok, [[now]]} <- query(ctx.conn, "SELECT toUnixTimestamp64Micro(now64(6))", %{}) do
      deadline =
        System.monotonic_time(:millisecond) + Keyword.get(ctx.opts, :drain_timeout, 30_000)

      await_inserts(ctx.conn, now, deadline)
    end
  end

  defp await_inserts(conn, started_before, deadline) do
    running =
      query(
        conn,
        "SELECT count() FROM system.processes WHERE query_kind = 'Insert' " <>
          "AND query_id != queryID() " <>
          "AND toUnixTimestamp64Micro(now64(6)) - toInt64(elapsed * 1000000) <= {t:Int64}",
        %{"t" => started_before}
      )

    case running do
      {:ok, [[0]]} ->
        {:ok, :ok}

      {:ok, [[count]]} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:ok, {:running, count}}
        else
          Process.sleep(20)
          await_inserts(conn, started_before, deadline)
        end

      {:error, _} = error ->
        error
    end
  end

  # Leaves a note on the table about where its first rows came from.
  # Informational; a server that refuses it changes nothing.
  defp comment(ctx, backfill) do
    text =
      "soot_segments #{Info.name(ctx.module)}: backfill #{backfill.status}, " <>
        "source blocks <= #{backfill.boundary} (#{backfill.rows} rows)"

    # MODIFY COMMENT takes a literal, not a query parameter.
    query(
      ctx.conn,
      "ALTER TABLE #{qualify(ctx.target, ctx.database)} MODIFY COMMENT #{SQL.quote_value(text)}",
      %{}
    )

    :ok
  end

  # ─── ClickHouse ────────────────────────────────────────────────────────

  @in_database "database = if({database:String} = '', currentDatabase(), {database:String})"

  defp in_source, do: @in_database <> " AND table = {table:String}"

  defp source_params(ctx), do: %{"database" => ctx.database || "", "table" => ctx.source}

  # The tables and views among `names` that exist, by name.
  defp objects(conn, database, names) do
    with {:ok, rows} <-
           query(
             conn,
             "SELECT name, engine, create_table_query FROM system.tables " <>
               "WHERE #{@in_database} AND name IN {names:Array(String)}",
             %{"database" => database || "", "names" => names}
           ) do
      {:ok,
       Map.new(rows, fn [name, engine, create_query] ->
         {name, %{engine: engine, create_query: create_query}}
       end)}
    end
  end

  defp present(objects, name, error),
    do: if(Map.has_key?(objects, name), do: :ok, else: {:error, error})

  defp source_table(module, opts) do
    Map.get_lazy(Keyword.get(opts, :source_tables, %{}), Info.name(module), fn ->
      "telemetry_" <> Atom.to_string(Info.source_stream(module))
    end)
  end

  defp qualify(table, nil), do: table
  defp qualify(table, database), do: "#{database}.#{table}"

  defp run(_conn, [], _opts), do: :ok

  defp run(conn, [statement | rest], opts) do
    if Keyword.get(opts, :dry_run, false) do
      :ok
    else
      timeout = Keyword.get(opts, :timeout, 60_000)

      case Ch.query(conn, String.trim_trailing(statement, ";"), %{}, timeout: timeout) do
        {:ok, _} -> run(conn, rest, opts)
        {:error, reason} -> {:error, {:clickhouse, reason}}
      end
    end
  end

  defp query(conn, statement, params) do
    case Ch.query(conn, statement, params) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, reason} -> {:error, {:clickhouse, reason}}
    end
  end

  @doc """
  The options a connection is opened with when none is given:
  `config :soot_segments, clickhouse: [...]`, or else those of
  `SootTelemetry.Writer.ClickHouse`.
  """
  @spec connection_options() :: keyword()
  def connection_options do
    case Application.get_env(:soot_segments, :clickhouse) do
      options when is_list(options) ->
        options

      nil ->
        if Code.ensure_loaded?(SootTelemetry.Writer.ClickHouse) do
          SootTelemetry.Writer.ClickHouse.connection_options()
        else
          raise "soot_segments: no ClickHouse connection configured. Set " <>
                  "`config :soot_segments, clickhouse: [hostname: ..., port: ..., database: ...]`"
        end
    end
  end

  defp with_conn(opts, fun) do
    case Keyword.fetch(opts, :conn) do
      {:ok, conn} ->
        fun.(conn)

      :error ->
        if !Code.ensure_loaded?(Ch) do
          raise "soot_segments: applying SQL needs the :ch package. " <>
                  "Add `{:ch, \"~> 0.9\"}` to your dependencies."
        end

        options = connection_options()
        {:ok, _} = Application.ensure_all_started(:ch)
        {:ok, conn} = Ch.start_link(Keyword.put(options, :pool_size, 1))

        try do
          case Ch.query(conn, "SELECT 1") do
            {:ok, _} -> fun.(conn)
            {:error, reason} -> {:error, {:unreachable, unreachable(options, reason)}}
          end
        after
          GenServer.stop(conn)
        end
    end
  end

  defp unreachable(options, reason) do
    where =
      "#{options[:scheme] || "http"}://#{options[:hostname] || "localhost"}:" <>
        "#{options[:port] || 8123}"

    "ClickHouse at #{where} (database #{options[:database] || "default"}) did not answer: " <>
      Exception.message(reason)
  end
end
