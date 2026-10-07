FROM hexpm/elixir:1.20.2-erlang-29.0.5-debian-bookworm-20260713-slim AS source
ENV MIX_ENV=prod ERL_FLAGS="+S 4:4"
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates build-essential git \
    && rm -rf /var/lib/apt/lists/*
RUN mix local.hex --force && mix local.rebar --force
WORKDIR /src
COPY apps/loom_core apps/loom_core
COPY apps/loom_store apps/loom_store
COPY apps/loom_trace apps/loom_trace
COPY packages/loom_elixir packages/loom_elixir
COPY packages/loom_client packages/loom_client
COPY packages/loom_server packages/loom_server
COPY packages/loom_dashboard packages/loom_dashboard
COPY examples/dashboard_host examples/dashboard_host
COPY examples/sample_worker examples/sample_worker
COPY examples/authoring_worker examples/authoring_worker

FROM source AS host-build
WORKDIR /src/examples/dashboard_host
RUN mix deps.get --only prod && mix release

FROM source AS worker-build
WORKDIR /src/examples/sample_worker
RUN mix deps.get --only prod && mix release

FROM debian:bookworm-slim AS runtime
RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates libstdc++6 libncurses6 libssl3 curl python3 util-linux \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --uid 1000 --create-home loom
ENV LANG=C.UTF-8 ERL_FLAGS="+S 4:4" RELEASE_TMP=/tmp
WORKDIR /app
COPY docker/release.sh /app/release.sh
USER loom
ENTRYPOINT ["/bin/sh", "/app/release.sh"]

FROM runtime AS host
COPY --from=host-build --chown=loom:loom /src/examples/dashboard_host/_build/prod/rel/dashboard_host ./
CMD ["bin/dashboard_host", "start"]

FROM runtime AS worker
COPY --from=worker-build --chown=loom:loom /src/examples/sample_worker/_build/prod/rel/sample_worker ./
CMD ["bin/sample_worker", "start"]
