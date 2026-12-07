# Loom service

The durable server for a folder of workflows, as a release and a Docker image: no
Elixir to write. [Run Loom for your workflows](../../docs/durable-server.md) explains
the folder, the settings and how to start it.

This package only starts [`Loom.Server.Service`](../loom_server/lib/loom/server/service.ex)
and exits when it stops. To build the release without Docker:

```sh
cd packages/loom_service
mix deps.get
MIX_ENV=prod mix release
_build/prod/rel/loom/bin/migrate      # with LOOM_PG_ADMIN_USERNAME set
_build/prod/rel/loom/bin/loom start
```
