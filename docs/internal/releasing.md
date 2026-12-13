# Releasing Loom

A release is a commit on `main` that sets the new version, a qualification record in a
second commit, two tags (`vX.Y.Z` and `packages/loom_go/vX.Y.Z`) and a GitHub release.
Publishing the release starts `.github/workflows/release.yml`, which builds the server
image and the SDK packages from the tag.

Every check runs on one unchanged source tree. Reports carry its source digest, which
leaves documentation out. Bump the version **before** the release check: the bump changes
the digest.

## Steps

1. **Prepare the machine.** Fetch every project's locked dependencies, and install the AI
   libraries the adapter tests use (`ai` 7, `@ai-sdk/mcp`, `openai-agents`,
   `cryptography`, kept in `~/.cache/loom-release` or `$LOOM_RELEASE_CACHE`):

   ```sh
   python3 scripts/release/prepare.py
   export LOOM_AI_SDK_DIR=... LOOM_OPENAI_AGENTS_DIR=...   # as it prints
   ```

   The Airlock adapter's gates need an Airlock checkout (`LOOM_AIRLOCK_PATH`, or the
   sibling `../airlock`); browser gates need `CHROMIUM_PATH` when Playwright's own
   Chromium is not installed.

2. **Bump and write the notes.** `python3 scripts/release/bump.py OLD NEW` changes every
   file that names the version and lists any other place that still names the old one.
   Add a file there to `FILES` if it names the current version. Write
   `docs/releases/vNEW.md`. If a schema version changed, check the docs for a stale
   "schema **N**", and bump the schema list in
   `examples/embedded_host/scripts/qualify_release.exs`. Commit as `Loom vNEW`.

3. **Release check**, the PostgreSQL release qualification with every gate, in one run:

   ```sh
   python3 scripts/check_postgres_release.py --output ~/.cache/loom-release/run-NEW-1
   ```

   It stops at the first failed gate; `report.json` names it. A failed run is repeated
   whole once the cause is fixed: no gate is carried over from an earlier attempt.

4. **The suites it does not cover**, on the same commit:

   ```sh
   (cd packages/loom_server && mix test)
   (cd packages/loom_client && mix test)
   (cd packages/loom_authoring && mix test)
   (cd packages/loom_elixir && mix test)
   python3 scripts/check_python_worker.py --require-adapters
   python3 scripts/check_postgres_server.py --output DIR
   python3 scripts/check_durable_server.py --output DIR --browser --upgrade-from vOLD
   python3 scripts/check_durable_server.py --output DIR --image IMAGE
   ```

   `--require-adapters` fails where a missing library would otherwise skip the adapter
   tests. On a machine with little memory, add `ERL_FLAGS="+S 2:2"` and
   `--max-cases 1` to the Mix runs.

5. **Qualification record.** Copy the reports with local paths removed and write the
   evidence index, then write `README.md` beside them (follow the previous release's):

   ```sh
   python3 scripts/release/make_evidence.py ~/.cache/loom-release/run-NEW-1 docs/internal/qualification/vNEW
   ```

   No report, log or commit may hold a home directory, host name or OS fingerprint.
   Commit as `Loom vNEW: qualification record`.

6. **Tag, push and publish.**

   ```sh
   git tag -a vNEW -m "Loom vNEW"
   git tag -a packages/loom_go/vNEW -m "Loom Go SDK vNEW"
   git push origin main vNEW packages/loom_go/vNEW
   python3 scripts/release/github_notes.py vNEW > notes.md
   gh release create vNEW --verify-tag --latest --title "Loom vNEW" --notes-file notes.md
   ```

   The tags name the record commit, which changes no source, so its digest is the one
   the reports carry. A release is done only
   when it is on the Releases page and its Release workflow has passed:
   `gh run list --workflow release.yml`.

## Registry publishing

The Release workflow always attaches the npm tarball and the Python distributions to the
GitHub release, and pushes `ghcr.io/absmach/loom-server:vNEW` for amd64 and arm64.
Publishing to npm and PyPI is switched on per registry once a trusted publisher is set
up there:

| Registry | Publisher settings | Repository variable |
| --- | --- | --- |
| npmjs.com, package `loom-sdk` | owner `absmach`, repository `loom`, workflow `release.yml` | `PUBLISH_NPM=true` |
| pypi.org, project `loom-worker` | owner `absmach`, repository `loom`, workflow `release.yml`, environment `pypi` | `PUBLISH_PYPI=true` |

PyPI accepts a trusted publisher for a project that does not exist yet (a "pending
publisher"); npm sets one up only on a package that exists, so its first version is
published by hand from the release's tarball, after which the publisher can be added:

```sh
gh release download vX.Y.Z -p 'loom-sdk-*.tgz'
npm publish loom-sdk-X.Y.Z.tgz --access public
```

An `NPM_TOKEN` secret, if set, is used instead of trusted publishing. To publish a tag that is already released, run the workflow by
hand: `gh workflow run release.yml -f tag=vX.Y.Z`. Registries refuse a version they
already hold.
