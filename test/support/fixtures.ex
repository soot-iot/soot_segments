defmodule SootSegments.Test.Fixtures.VibrationP95 do
  @moduledoc false
  use SootSegments.Segment.Definition

  segment do
    name :vibration_p95
    source_stream :vibration
    granularity :hour
    retention months: 24

    filter tenant_id: "acme"

    dimensions do
      dimension :tenant_id
      dimension :device_id
    end

    metrics do
      metric :axis_x_p95, :quantile, column: :axis_x, q: 0.95
      metric :axis_x_avg, :avg, column: :axis_x
      metric :samples, :count
    end
  end
end

defmodule SootSegments.Test.Fixtures.VibrationP95V2 do
  @moduledoc """
  Same `:name` as `VibrationP95` but a different definition. Used to
  exercise the registry's definition-change path (new fingerprint →
  new version, prior current → deprecated, SegmentRow updated).
  """
  use SootSegments.Segment.Definition

  segment do
    name :vibration_p95
    source_stream :vibration
    granularity :hour
    retention months: 24

    filter tenant_id: "acme"

    dimensions do
      dimension :tenant_id
      dimension :device_id
    end

    metrics do
      metric :axis_x_p95, :quantile, column: :axis_x, q: 0.95
      metric :axis_x_avg, :avg, column: :axis_x
      metric :axis_x_p99, :quantile, column: :axis_x, q: 0.99
      metric :samples, :count
    end
  end
end

defmodule SootSegments.Test.Fixtures.HeartbeatFiveMinute do
  @moduledoc "Five-minute granularity fixture for end-to-end DDL coverage."
  use SootSegments.Segment.Definition

  segment do
    name :heartbeat_five_minute
    source_stream :heartbeat
    granularity :five_minute

    dimensions do
      dimension :device_id
    end

    metrics do
      metric :beats, :count
    end
  end
end

defmodule SootSegments.Test.Fixtures.PowerDaily do
  @moduledoc false
  use SootSegments.Segment.Definition

  segment do
    name :power_daily
    source_stream :power
    granularity :day

    dimensions do
      dimension :tenant_id
      dimension :device_id
    end

    metrics do
      metric :watts_avg, :avg, column: :watts
      metric :watts_max, :max, column: :watts
    end
  end
end

defmodule SootSegments.Test.Fixtures.Streams.Vibration do
  @moduledoc """
  The `soot_telemetry` stream `VibrationP95` rolls up, as its README
  declares it. `axis_x` is an optional `Float32`, so its ClickHouse
  column is `Nullable(Float32)`.
  """
  use SootTelemetry.Stream.Definition

  telemetry_stream do
    name :vibration
    tenant_scope :per_tenant

    fields do
      field :ts, :timestamp_us, required: true
      field :ingest_ts, :timestamp_us, server_set: true
      field :device_id, :string, dictionary: true, server_set: true, required: true
      field :tenant_id, :string, dictionary: true, server_set: true, required: true
      field :axis_x, :float32
      field :axis_y, :float32
      field :sequence, :uint64, monotonic: true
    end

    clickhouse do
      order_by [:tenant_id, :device_id, :ts]
      partition_by "toYYYYMM(ts)"
    end
  end
end

defmodule SootSegments.Test.Fixtures.Streams.Power do
  @moduledoc "Source stream of `PowerDaily`: required `Float64` and unsigned columns."
  use SootTelemetry.Stream.Definition

  telemetry_stream do
    name :power
    tenant_scope :per_tenant

    fields do
      field :ts, :timestamp_ms, required: true
      field :device_id, :string, dictionary: true, server_set: true, required: true
      field :tenant_id, :string, dictionary: true, server_set: true, required: true
      field :watts, :float64, required: true
      field :pulses, :uint32, required: true
    end

    clickhouse do
      order_by [:tenant_id, :device_id, :ts]
    end
  end
end

defmodule SootSegments.Test.Fixtures.Streams.Heartbeat do
  @moduledoc """
  Source stream of `HeartbeatFiveMinute` and `HeartbeatByFirmware`:
  second-precision `ts`, an optional string and an integer column that
  segments group by.
  """
  use SootTelemetry.Stream.Definition

  telemetry_stream do
    name :heartbeat
    tenant_scope :shared

    fields do
      field :ts, :timestamp_s, required: true
      field :device_id, :string, server_set: true, required: true
      field :firmware, :string
      field :channel, :uint16, required: true
      field :uptime_s, :uint64
    end

    clickhouse do
      order_by [:device_id, :ts]
    end
  end
end

defmodule SootSegments.Test.Fixtures.PowerHourlyFromModule do
  @moduledoc """
  Names its source by stream module, so it is checked against the
  stream's fields when it compiles.
  """
  use SootSegments.Segment.Definition

  segment do
    name :power_hourly
    source_stream SootSegments.Test.Fixtures.Streams.Power

    filter pulses: 3

    dimensions do
      dimension :device_id
    end

    metrics do
      metric :watts_avg, :avg, column: :watts
      metric :pulses_sum, :sum, column: :pulses
    end
  end
end

defmodule SootSegments.Test.Fixtures.PowerMismatch do
  @moduledoc """
  Names its source stream by name only and does not fit it: caught at
  registration when the `:power` stream is configured.
  """
  use SootSegments.Segment.Definition

  segment do
    name :power_mismatch
    source_stream :power

    filter pulses: "many"

    dimensions do
      dimension :site
    end

    metrics do
      metric :amps_avg, :avg, column: :amps
      metric :devices, :max, column: :device_id
    end
  end
end

defmodule SootSegments.Test.Fixtures.HeartbeatByFirmware do
  @moduledoc """
  Groups by a nullable string and an integer column, covers every
  aggregation, filters on a source column that is also a dimension, and
  overrides the target prefix.
  """
  use SootSegments.Segment.Definition

  segment do
    name :heartbeat_by_firmware
    source_stream :heartbeat
    granularity :minute
    retention days: 30
    target "hb_by_fw"

    raw_where "firmware IS NULL OR firmware != 'skip'"

    dimensions do
      dimension :firmware
      dimension :channel
    end

    metrics do
      metric :beats, :count
      metric :uptime_sum, :sum, column: :uptime_s
      metric :uptime_avg, :avg, column: :uptime_s
      metric :uptime_min, :min, column: :uptime_s
      metric :uptime_max, :max, column: :uptime_s
      metric :uptime_p50, :quantile, column: :uptime_s, q: 0.5
    end
  end
end

defmodule SootSegments.Test.LoseRace do
  @moduledoc """
  Makes the next create on a resource lose a race: when armed with
  `arm/1`, a competing row with the same attributes is written just
  before the create's own uniqueness check runs, as if another caller
  had registered the same segment a moment earlier.
  """
  use Ash.Resource.Change

  @doc "Arm the next create on `resource` in the calling process."
  @spec arm(module()) :: :ok
  def arm(resource) do
    Process.put({__MODULE__, resource}, true)
    :ok
  end

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(
      changeset,
      fn changeset ->
        if Process.delete({__MODULE__, changeset.resource}) do
          Ash.Seed.seed!(changeset.resource, Map.delete(changeset.attributes, :id))
        end

        changeset
      end,
      prepend?: true
    )
  end
end

defmodule SootSegments.Test.CustomSegmentRow do
  @moduledoc """
  A consumer-style `SegmentRow`, declared the way
  `mix soot_segments.install` generates it (minus AshPostgres). Tests
  point `config :soot_segments, :segment_row` at it to prove the
  configured resource is the one used.
  """
  use Ash.Resource,
    otp_app: :soot_segments,
    domain: SootSegments.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [SootSegments.Resource.SegmentRow],
    fragments: [SootSegments.DefaultPolicies]

  ets do
    private? false
  end

  changes do
    change SootSegments.Test.LoseRace, on: [:create]
  end
end

defmodule SootSegments.Test.CustomSegmentVersion do
  @moduledoc "Counterpart of `SootSegments.Test.CustomSegmentRow`."
  use Ash.Resource,
    otp_app: :soot_segments,
    domain: SootSegments.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [SootSegments.Resource.SegmentVersion],
    fragments: [SootSegments.DefaultPolicies]

  ets do
    private? false
  end

  changes do
    change SootSegments.Test.LoseRace, on: [:create]
  end
end
