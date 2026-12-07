defmodule SootSegments.Resource.SegmentRow.Changes do
  @moduledoc false

  defmodule Transition do
    @moduledoc false
    # Moves `status` to `:to`, refusing when the row is not in one of
    # the `:from` statuses.
    use Ash.Resource.Change

    @impl true
    def change(changeset, opts, _context) do
      from = Keyword.fetch!(opts, :from)
      to = Keyword.fetch!(opts, :to)
      current = changeset.data.status

      if current in from do
        Ash.Changeset.force_change_attribute(changeset, :status, to)
      else
        Ash.Changeset.add_error(changeset,
          field: :status,
          message: "cannot #{changeset.action.name} a segment that is #{current}"
        )
      end
    end
  end
end
