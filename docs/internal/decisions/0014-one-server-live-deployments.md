# ADR 0014: One server, with deployments it remembers

**Status:** Accepted (7 December 2026); built in v0.3.2

## Context

`loom_service` runs a folder of workflows on PostgreSQL without any Elixir. Three
things about its first version are not good enough:

- The dashboard lives in another server, the Compose example host, with demo sign-in.
- Changing a workflow takes a restart. Removing a file also removes the operations that
  unfinished runs of it still need.
- An application token may do whatever is not listed as forbidden, so an action added
  later is open to it by default.

## Decision

**One server.** `loom_service` serves the API and the dashboard. People sign in to the
dashboard with a token from a file, as applications and workers do; a session ends when
its token is removed. Compose runs this server. `examples/dashboard_host` goes back to
being an example of embedding.

**Deployments live in the database.** A deployment is a set of workflow definitions and
the settings of their operations. It is data only: an operation is a remote one or a
declared HTTP destination, never code.

- The folder is one way to deploy. The server deploys it at start and whenever it
  changes. A folder with a mistake changes nothing, and the mistake is reported.
- The API is the other way, so an agent can validate, deploy and run a workflow without
  access to the server's files. It needs the operator token. It cannot add HTTP
  destinations: which addresses the server calls, and with which of its secrets, stays
  with whoever controls its files.
- Each source holds what it deployed. The folder retires only its own versions, and the
  API cannot retire those of the folder.
- A deployed version never changes. Other content under the same name and version is
  refused: deploy a new version.
- Retiring a version, or removing its file, stops new runs of it. Its operations stay,
  so its runs finish and a failed one can still be retried later. An operator can remove
  an operation that no active version names.
- A server that starts with a mistake in its folder serves what was deployed before:
  after a crash, a typo must not keep unfinished runs from going on.

**Permissions are granted, not withheld.** Each kind of token has a list of the actions
it may do. A test fails when the engine asks about an action no list mentions.

## Consequences

- The engine reads its operations through one registry (`loom_operations`) that joins
  those the host configured with those deployed. The host's always win.
- Deployments use the instance's existing settings records: no schema change.
- Rate limits, circuit breakers and leases for the whole server stay in
  `operations.json` and are read at start. The API already changes limits and breakers
  at run time.
- Embedded hosts are unaffected until they call the deployment API.
