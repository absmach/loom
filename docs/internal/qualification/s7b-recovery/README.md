# S7b recovery and deployment evidence

This batch retains 79 cross-service contract tests (57 Atomic, 22 controller),
fresh migrations and cleanup, using Atomic's pinned Loom packages. The six shadow
scenarios remain synthetic. See `integration-report.json` for source hashes and
`local-checks.json` for full-suite counts and container evidence.

Reproduce the integration check from the Loom root:

```sh
python3 scripts/check_atomic_shadow.py --output /tmp/atomic-s7b-recheck
```

Build the Atomic image from its repository using authorized SSH credentials:

```sh
docker buildx build --ssh default \
  --secret id=github_known_hosts,src=$HOME/.ssh/known_hosts \
  --load -t atomic:s7b-qualification .
```

[BuildKit SSH mounts](https://docs.docker.com/build/building/secrets/) forward the
agent for dependency fetching; credentials are not copied into image layers.
The retained image digest identifies the qualified source build, not a registry
publication. `release-check.py` runs all migrations from that image against an
owned disposable PostgreSQL database and removes its containers/network. It uses
generated fixture secrets, no external Atom/model service, and writes its migration
log to `/tmp/atomic-s7b-release-migrate.log`.

```sh
python3 docs/internal/qualification/s7b-recovery/release-check.py
```

The release smoke additionally verified non-root execution, writable `/app/state`
and both packaged Loom modules. Full Atomic precommit and architecture checks
passed. Provider/browser/end-to-end legacy parity and production cutover remain
open as described in the S7 integration design; these results do not claim them.
