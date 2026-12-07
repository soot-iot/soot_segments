# The tests tagged `:clickhouse` create and drop databases on a real
# ClickHouse server. They run only against a server named explicitly:
# there is no default URL, so they can never end up writing to whatever
# happens to listen on localhost:8123.
exclude =
  if System.get_env("SOOT_SEGMENTS_TEST_CLICKHOUSE_URL") in [nil, ""] do
    IO.puts("""
    Skipping the tests tagged :clickhouse: SOOT_SEGMENTS_TEST_CLICKHOUSE_URL is not set.
    Point it at a throwaway ClickHouse to run them (see "Tests" in the README).
    """)

    [:clickhouse]
  else
    []
  end

ExUnit.start(capture_log: true, exclude: exclude)
