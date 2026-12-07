defmodule SootSegments.Segment.Dimension do
  @moduledoc """
  A source column the segment rolls up by (`GROUP BY` term). Stored in
  the target table as a string.
  """

  defstruct [
    :name,
    __spark_metadata__: nil
  ]

  @type t :: %__MODULE__{
          name: atom()
        }
end
