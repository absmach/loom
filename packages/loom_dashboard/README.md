# Loom Dashboard

An optional Phoenix LiveView workflow explorer, embedded in the product that owns
its Loom instance. All engine reads go through the Elixir SDK. The dashboard owns
no scheduler, worker pool, database, endpoint or authentication system.

This first slice supplies **Runs** and **Run detail**: URL filters, page cursors,
step graph with pan/zoom, selected step, attempts, elapsed time, bounded results/log
excerpts, approval candidate/evidence and ordered event history. It is read-only;
hosts still submit workflows and make decisions through the Control API.

Try the [runnable host](../../examples/dashboard_host/README.md). Current qualification:
Elixir 1.20.2 / OTP 29, Phoenix 1.8.14 and LiveView 1.2.12.

## 1. Add the package and start an instance

For a sibling source checkout:

```elixir
{:loom_dashboard, path: "../loom/packages/loom_dashboard"}
```

For a Git dependency, pin a tested commit:

```elixir
{:loom_dashboard, git: "<your Loom repository URL>", ref: "<commit SHA>",
 subdir: "packages/loom_dashboard"}
```

The complete Git checkout supplies the sibling SDK/core/store packages. These
packages are not published to Hex yet. Start your named `Loom.Instance` using the
[SDK guide](../loom_elixir/README.md). Mnesia remains the sole durable backend;
configure its directory and release load mode as described there.

## 2. Resolve the signed host session

```elixir
defmodule MyApp.LoomDashboardAccess do
  @behaviour Loom.Dashboard

  @impl true
  def resolve(%{"user_token" => token}) do
    # Product-owned lookups: recheck current access on every call.
    with {:ok, actor} <- MyApp.Accounts.current_actor(token),
         {:ok, context} <- MyApp.Workflows.authorized_context(actor) do
      {:ok, %{instance: MyApp.Loom, context: context, title: "My workspace"}}
    else
      _ -> {:error, :forbidden}
    end
  end

  def resolve(_), do: {:error, :forbidden}
end
```

`context` is the native versioned scope/actor envelope accepted by the SDK. The
resolver must perform current host authorization, including revocation checks;
returning a previously cached user from the session alone is insufficient. URL
parameters supply only filters and resource IDs, never actor identity or authority.
Native query authorization also runs for every read and subscription poll. A denied
refresh clears the view's data; access is rechecked at most one second later during
an otherwise idle connection. Previously delivered browser content cannot be recalled.

Mount in the host's authenticated browser pipeline (session, CSRF protection and
root layout). Host `on_mount` hooks may enforce redirects or additional checks:

```elixir
import Loom.Dashboard.Router

scope "/" do
  pipe_through [:browser, :require_authenticated_user]
  loom_dashboard "/loom", resolver: MyApp.LoomDashboardAccess
end
```

The resolver runs on both initial rendering and live navigation. Optional
`on_mount: [...]` hooks run before it; use a distinct `as: :another_dashboard`
when mounting more than once. The host supplies its standard `/live` socket with
signed session connect information and a CSRF-enabled LiveSocket.

## 3. Serve the packaged assets

Add before your router in the host endpoint:

```elixir
plug Plug.Static,
  at: "/loom-assets",
  from: {:loom_dashboard, "priv/static"},
  only: ~w(v1)
```

Include the compiled stylesheet in the host root layout:

```heex
<link rel="stylesheet" href="/loom-assets/v1/dashboard.css" />
```

Register the graph hook in the host's existing LiveSocket client. A browser module
can import the served hook directly:

```javascript
import { LoomGraph } from "/loom-assets/v1/hooks.js";
const liveSocket = new LiveSocket("/live", Socket, {
  params: { _csrf_token: csrfToken },
  hooks: { ...existingHooks, LoomGraph }
});
liveSocket.connect();
```

If using a bundler, resolve that same `priv/static/v1/hooks.js` from the dependency
checkout, or keep the URL import external. This package deliberately does not ship a
second Phoenix/LiveView client; the host uses the client matching its own dependency.
The example includes a prebuilt host bundle. CSS is scoped below `.loom-dashboard`
and contains no global reset. The host can override its CSS variables. No host
Tailwind configuration or package asset rebuild is needed for release deployment.
The graph uses SVG plus small JS hooks; all reads and page rendering remain LiveView.

## Updates, limits and ownership

- Detail views subscribe through `Loom.Subscription`; notification pages trigger
  fresh queries, then are acknowledged. A one-second refresh also updates lists,
  timing and authorization. Reconnection queries the persisted snapshot/history.
- Closing the view ends its subscription. Execution remains under the host's
  instance supervisor and continues independently.
- List pages contain 20 rows; status/name/run-ID filters apply before paging. Stats
  describe the current page. Native ordering is by opaque workflow ID, not time.
- History pages contain 12 ordered events. The URL stores `q`, `status`, `after`,
  `step` and `event_after`, so views can be bookmarked. Starting from the first
  page is necessary to see new rows that sort before the current cursor.
- Results/candidates and log excerpts use the native bounded projection. An omitted
  result shows its digest; the dashboard does not invent an artifact download.
  Unknown timing is shown as `—`; logs are absent unless captured by the worker.
- No approval/cancellation buttons, worker-management or cost screens yet. The
  sample launch button belongs to the demo host, not the dashboard package.
- This is the first dashboard checkpoint. Atomic Mnesia transitions, durable effect
  dispatch, retries and production scaling/recovery qualification remain later slices.
  In particular, the current engine suspends unfinished runs after instance restart.

## Develop and check

```sh
mix deps.get
mix test
mix format --check-formatted
npm ci
npm run build
```

Only dashboard development needs Node/Tailwind. Commit the resulting
`priv/static/v1` assets and the example host's compiled client together. The
repository [testing guide](../../docs/internal/testing.md) includes browser and
clean Git consumer/release checks.
