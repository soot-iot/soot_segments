# The `segment do ... end` DSL. Maintained by
# `mix spark.formatter --extensions SootSegments.Segment`.
spark_locals_without_parens = [
  column: 1,
  dimension: 1,
  dimension: 2,
  filter: 1,
  granularity: 1,
  metric: 2,
  metric: 3,
  name: 1,
  q: 1,
  raw_where: 1,
  retention: 1,
  source_stream: 1,
  target: 1
]

# `soot_telemetry` stream DSL calls used by the test fixtures. It is a
# test-only dependency, so it cannot be listed in `import_deps`.
test_locals_without_parens = [
  field: 2,
  field: 3,
  order_by: 1,
  partition_by: 1,
  tenant_scope: 1
]

[
  import_deps: [:ash, :spark],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: spark_locals_without_parens ++ test_locals_without_parens,
  export: [
    locals_without_parens: spark_locals_without_parens
  ]
]
