# Contributing to Loom

Thank you for helping improve Loom. This project follows the
[Code of Conduct](CODE_OF_CONDUCT.md); please report unacceptable behavior to
[abuse@absmach.eu](mailto:abuse@absmach.eu).

## Reporting issues

Search the [existing issues](https://github.com/absmach/loom/issues) first, then open a
bug report or feature request from the templates. A good bug report names the Loom
version, how Loom runs, and the smallest workflow or command that shows the problem.
Report security problems privately, as described in [SECURITY.md](SECURITY.md).

**Please ask first** in an issue before starting a large change, such as a new feature
or a change to execution or storage, so that it fits the project's direction.

## Making a change

Start with the [developer guide](docs/internal/development.md) for setup, package
ownership and a normal change workflow. Read the [architecture](docs/internal/architecture.md)
before changing execution or storage, and select the smallest relevant checks from
[Testing](docs/internal/testing.md).

Loom's generic engine stays in Erlang. Elixir SDK, dashboard and coding-product
behavior live in their packages. Product code consumes the public SDK; it does not
introduce a second scheduler or private workflow database. PostgreSQL is the only
durable store. Explicit ETS fixtures remain useful for fast unit tests.

For a contribution, describe the concrete behavior change, explain compatibility
or recovery implications, include focused evidence and update the affected usage
reference. Do not change unrelated files, regenerate assets without a source change,
include credentials, or claim a test profile that was not run. Ordinary changes do
not require the full qualification matrix or live model calls.

Current user guides live in `docs/`; package READMEs own API contracts. Keep one
[active roadmap](docs/internal/roadmap.md). Completed plans belong in the
[archive](docs/archive/README.md), while immutable qualification reports and corpora
remain in their evidence directories. Run `python3 scripts/check_docs.py` after
moving or editing documentation; it checks local paths and heading anchors.

## License headers

Every source file starts with the Apache-2.0 header:

```
Copyright (c) Abstract Machines
SPDX-License-Identifier: Apache-2.0
```

in the file's comment syntax. `python3 scripts/license_headers.py` checks this in CI, and
`python3 scripts/license_headers.py --fix` adds the header to new files.

## Signing off commits

Every commit must be signed off. By signing off you certify the
[Developer Certificate of Origin](https://developercertificate.org/): that you wrote
the change, or otherwise have the right to submit it under the project's license.
A signed-off commit carries this line, with your real name and email:

```
Signed-off-by: Jane Doe <jane.doe@example.com>
```

With `user.name` and `user.email` set in your Git configuration, `git commit -s` adds it.

## Releasing

Publishing a GitHub release for a tag runs `.github/workflows/release.yml`, which
builds from the tag and publishes:

- the durable server's image, `ghcr.io/absmach/loom-server:<tag>`, for linux/amd64
  and linux/arm64, each built on a runner of its own architecture;
- the JavaScript SDK, attached to the release as `loom-sdk-<version>.tgz`, and on npm
  as `loom-sdk`;
- the Python SDK, attached as a wheel and source archive, and on PyPI as `loom-worker`.

npm and PyPI are published to by trusted publishing, with no stored token: each
registry trusts this repository's `release.yml` (on PyPI, in the `pypi`
environment). The repository variables `PUBLISH_NPM` and `PUBLISH_PYPI` switch each
on once that trust is configured. An `NPM_TOKEN` secret, if set, is used instead.

`packages/loom_js/package.json` and `packages/loom_python/pyproject.toml` must carry
the tag's version. To publish an earlier tag, run the workflow by hand with that tag.

## License

By contributing, you agree that your contributions are licensed under the
[Apache License 2.0](LICENSE).
