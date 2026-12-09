defmodule SootSegments.Test.ClickHouse do
  @moduledoc """
  Throwaway-database helper for the tests tagged `:clickhouse`.

  The tests create and drop databases, so the server has to be named
  explicitly in `SOOT_SEGMENTS_TEST_CLICKHOUSE_URL`; without it
  `test/test_helper.exs` excludes the tag. Start a throwaway one with:

      docker run -d --rm --name soot-segments-ch -p 127.0.0.1:18123:8123 \\
        -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \\
        clickhouse/clickhouse-server:26.11-alpine

      SOOT_SEGMENTS_TEST_CLICKHOUSE_URL=http://127.0.0.1:18123 mix test

  `start!/0` creates a database with a random name and returns a
  connection whose default database it is, so the SQL under test runs
  with the unqualified names the library generates by default.
  """

  import ExUnit.Callbacks, only: [start_supervised!: 1, on_exit: 1]

  @doc "Yesterday (UTC) plus `offset` days, as an ISO 8601 date string."
  @spec date(integer()) :: String.t()
  def date(offset), do: Date.utc_today() |> Date.add(offset - 1) |> Date.to_iso8601()

  @doc "`time` (UTC) on yesterday plus `offset` days."
  @spec at(integer(), Time.t()) :: DateTime.t()
  def at(offset, time) do
    Date.utc_today() |> Date.add(offset - 1) |> DateTime.new!(time, "Etc/UTC")
  end

  @doc "The configured server's URL. Raises when the variable is not set."
  @spec url!() :: String.t()
  def url! do
    case System.get_env("SOOT_SEGMENTS_TEST_CLICKHOUSE_URL") do
      url when url in [nil, ""] ->
        raise "SOOT_SEGMENTS_TEST_CLICKHOUSE_URL is not set. The :clickhouse tests write to " <>
                "the server they are given and have no default; point the variable at a " <>
                "throwaway ClickHouse."

      url ->
        url
    end
  end

  @doc "Create a fresh database; returns `{connection, database_name}`."
  @spec start!() :: {pid(), String.t()}
  def start! do
    uri = URI.parse(url!())
    base = [scheme: uri.scheme, hostname: uri.host, port: uri.port, pool_size: 1]
    database = "soot_segments_test_" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

    admin = start_supervised!(Supervisor.child_spec({Ch, base}, id: :ch_admin))
    Ch.query!(admin, "CREATE DATABASE #{database}")

    on_exit(fn ->
      {:ok, cleanup} = Ch.start_link(base)
      Ch.query!(cleanup, "DROP DATABASE IF EXISTS #{database}")
    end)

    conn = start_supervised!(Supervisor.child_spec({Ch, base ++ [database: database]}, id: :ch))
    {conn, database}
  end

  @doc """
  Run a script exactly as the library emits it: `--` comment lines are
  dropped and each `;`-terminated statement is sent on its own (the HTTP
  interface takes one statement per request).
  """
  @spec run!(pid(), String.t()) :: :ok
  def run!(conn, script) do
    script
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(&1, "--"))
    |> Enum.join("\n")
    |> String.split(~r/;\s*(\n|\z)/, trim: true)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.each(&Ch.query!(conn, &1))
  end

  @doc "Run a SELECT; returns rows as maps keyed by column name."
  @spec select!(pid(), String.t()) :: [map()]
  def select!(conn, sql) do
    %Ch.Result{columns: columns, rows: rows} = Ch.query!(conn, String.trim_trailing(sql, ";"))
    Enum.map(rows, &Map.new(Enum.zip(columns, &1)))
  end

  @doc "Column names of a SELECT, in order."
  @spec columns!(pid(), String.t()) :: [String.t()]
  def columns!(conn, sql), do: Ch.query!(conn, String.trim_trailing(sql, ";")).columns
end
