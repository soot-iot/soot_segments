defmodule SootSegments.DefaultPolicies do
  @moduledoc """
  The default policies of the `SegmentRow` and `SegmentVersion`
  resources, as a `Spark.Dsl.Fragment`.

  The library's own resources (`SootSegments.SegmentRow`,
  `SootSegments.SegmentVersion`) and the modules
  `mix soot_segments.install` generates all take their policies from
  this fragment, so there is one definition:

      use Ash.Resource,
        domain: SootSegments.Domain,
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootSegments.Resource.SegmentRow],
        fragments: [SootSegments.DefaultPolicies]

  A `policies` block in the resource itself adds to these. To replace
  them, drop the fragment from `fragments:` and write the whole
  `policies` block in the resource. Keep
  `authorizers: [Ash.Policy.Authorizer]`: a resource without an
  authorizer is not protected at all.

  ## Who may do what

  | Actor | Access |
  | --- | --- |
  | none | Nothing. |
  | `role: :admin` (e.g. `SootSegments.Actors.admin/0`) | Every action. The resources have no `tenant_id`, so an admin is not scoped to a tenant. |
  | `SootSegments.Actors.system(:registry_sync)` | Every action. This is the actor `SootSegments.Registry`, `SootSegments.Query` and the mix tasks act as. |
  | anything else | Nothing. |
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    authorizers: [Ash.Policy.Authorizer]

  policies do
    bypass actor_attribute_equals(:role, :admin) do
      authorize_if always()
    end

    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :registry_sync)
    end
  end
end
