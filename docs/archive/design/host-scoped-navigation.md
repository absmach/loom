# Host-scoped dashboard navigation

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D4's ninth slice adds optional navigation between host-authorized workspaces and
instances. A workspace is a host-defined label for one trusted instance and native
context. It need not correspond to a tenant; different resources in the same
instance and separate instances both work. No fleet registry, instance discovery,
cross-scope query or combined totals are introduced. Native schema remains 4.

## Host contract

Implement both optional `Loom.Dashboard` callbacks:

```elixir
@impl true
def navigation(session) do
  # Query current membership using identity from the signed session.
  {:ok, %{default: "studio", targets: [
    %{id: "studio", label: "Studio"},
    %{id: "review", label: "Review workspace"}
  ]}}
end

@impl true
def resolve_target(session, id) do
  # Recheck current membership and map this opaque key through trusted host
  # configuration. Return the same access shape as resolve/1.
  MyProduct.DashboardAccess.resolve_authorized_workspace(session, id)
end
```

The example `navigation/1` return shape is illustrative; a real host must filter
its catalog using current authority. Both callbacks must return promptly and
handle their own upstream timeouts. Catalogs have 1–50 entries, unique IDs of
1–64 ASCII letters/digits/underscore/hyphen, UTF-8 nonblank labels of 1–160 bytes,
and a default that exists in the catalog. Catalog metadata is not a place for
credentials or hidden instance names. The dashboard keeps only IDs and labels.
Duplicate IDs, invalid/oversized catalogs, exceptions/exits, partial callback
implementations and malformed resolutions deny. There is no partial catalog or
fallback to another workspace on failure. A host with no visible workspace should
return an error; it must not offer an inaccessible default.

Legacy hosts with only `resolve/1` retain their original single-workspace view.
They reject explicit workspace selectors. Hosts adopting navigation should keep
`resolve/1` for existing host routes and deliberately define its default behavior.

## Links and authorization

`/loom?workspace=review` selects the opaque catalog key; native actor, tenant,
resource and instance values never come from that URL. An omitted selector uses
the host's current default. Explicit empty, malformed, unknown or revoked selectors
deny without default fallback. The selector is preserved through run links, graph
steps, attempts, evidence/activity searches, event/run pagination, range controls,
Needs attention, and return links. A host can safely rename labels without breaking
bookmarks by retaining stable opaque IDs; reassigning IDs changes their meaning and
should be avoided.

Every refresh and action resolves the current catalog and target using the host
session. Native SDK reads and commands continue to enforce native authorization.
A live session contains the signed session snapshot; the host must check current
membership/credential revocation in its callbacks rather than treating that
snapshot as a permanent grant. As with existing authorization, revocation can race
with a request already authorized; native command policy remains authoritative at
dispatch. This UI contract is not a transactional host-membership service.

Switching workspaces returns to Runs and resets filters, cursors, selected
run/step/attempt, log/activity buffers, and pending/prepared actions. Changes to
resolved instance/context also clear old data and stop old event subscriptions.
Failed reads clear workflow data, artifacts and metrics. A valid remaining catalog
stays visible so the operator can choose an accessible workspace. Failed catalog
reads clear the selector too. Obsolete subscription messages are ignored; a newly
authorized detail view creates a subscription with its new context. Back navigation
and reconnect resolve the URL again and never restore pending confirmations.
The selector disables LiveView form auto-recovery: reconnect must not replay a
workspace-change event and navigate away from the current run.

Totals describe the selected context. Shared worker ceilings and API telemetry
retain their separately authorized instance-wide meaning. Selecting another
resource in the same instance does not partition those shared measurements.

## Host routes and demo

Artifact catalog callbacks receive the resolved access. Hosts must carry their
opaque selector in artifact links and resolve it again at byte-delivery endpoints.
`Loom.Dashboard.Access.load(resolver, session, target)` returns
`{validated_catalog_or_nil, {:ok, access} | {:error, %{code: :forbidden}}}` for this
purpose. It does not replace artifact-specific or native attempt authorization.
Saved links cannot grant access by retaining an old selector.

The demo now offers Studio (the existing durable Mnesia resource), Review (another
resource in that instance), and Sandbox (a separate ephemeral ETS instance).
Review and Sandbox contain deterministic waiting-gate fixtures. Sandbox state
resets on restart and is excluded from Mnesia backup/restore; this is explicit demo
behavior, not a new durable backend. The existing submission form and demo metrics
endpoint continue targeting Studio. Artifact links resolve their selected workspace
and native attempt before serving the report. No provider or LLM calls are needed.

## Qualification boundary

Unit contracts cover legacy hosts, strict selector membership, malformed/duplicate/
oversized catalogs and resolver failures. Host LiveView tests exercise two native
resources, a separate instance, scoped pagination and filters, saved artifacts,
revocation before confirmation, removal of stale data, and stopping old subscriptions.
Browser checks cover desktop/mobile switching, browser history, reconnect, detail
and artifact selection, invalid targets, and discarded approval confirmations.

This slice does not close D4. Representative simultaneous viewer/executor load,
query/render latency and storage/memory growth qualification remain.
