# Candidate lockfiles and declared execution images

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This D6 slice extends the existing evaluation environment inventory with opt-in
dependency lockfile identities and an optional configured image digest. These
records use the same inspection, comparison and retention contracts as runtime
versions. They add no native engine fields or product dependencies to the engine.

## Loom Code configuration

Set these trusted, host-owned options on a repository:

```elixir
%{
  path: "/srv/repos/backend",
  checks: [{"mix", ["test"]}],
  evaluation_lockfiles: ["mix.lock"],
  evaluation_image_digest: "sha256:" <> String.duplicate("a", 64)
}
```

The digest above is an example; supply the digest from your deployment. Both
options are optional. Defaults are `[]` and `nil`; existing hosts do not acquire
additional probes automatically. Workflow input cannot select paths or images.

Choose at most three distinct root filenames from `mix.lock`, `package-lock.json`,
`pnpm-lock.yaml`, `yarn.lock`, `uv.lock`, `poetry.lock`, `Cargo.lock`, `Gemfile.lock`,
`composer.lock`, and `go.sum`. Absolute paths, traversal, nested paths, unknown names,
duplicates and larger selections are rejected at configuration time. Image values
must be `sha256:` followed by exactly 64 lowercase hexadecimal digits; tags and
registry URLs are not accepted by this Code configuration option.

## Capture and meaning

Runtime and Git versions are observed before checks as before. After checks, the
existing validation operation records its candidate tree. A bounded `git ls-tree`
query then reads selected regular-file blob identities from that exact tree, with
Git replacement objects disabled. It does not read lockfile contents, follow working
tree symlinks, execute dependency tools or apply text conversion. Regular executable
files are accepted; symlinks, directories and missing entries are omitted.

The query has a one-second/2048-byte limit, bounded by the operation's configured
timeout; the native operation deadline still applies. Observation failure leaves
lockfile evidence unknown and does not independently fail validation. Names appear
as **Candidate lockfile: mix.lock**, kind **Dependency**, source **Observed**, with
`git-sha1:` or `git-sha256:` blob identity. These are Git object hashes, including
Git's object header, not raw-file SHA digests. Both object formats are qualified.

This describes the candidate after checks. It does not prove that those dependencies
were installed or used by the checks, or that checks left the environment unchanged.
Lockfiles can describe transitive dependencies, but Loom does not interpret their
contents or claim a complete software inventory. Repositories with nested manifests
require a future profile; this slice does not walk directories or scan unknown files.

The image appears as **Execution image (configured)**, kind **Image**, source
**Declared**. It is the host's assertion, not an observation of the running container.
Loom neither starts a container nor queries a registry or deployment service. The
digest and candidate identities are recorded in validation output and carried into
the reviewed candidate; inspection never replaces them using current configuration.

The combined inventory remains bounded to eight entries and 2048 JSON bytes. Runtime
entries take precedence, followed by observed lockfiles in Git order and the declared
image. Any entry that would exceed these bounds is omitted. All inventories remain
explicitly partial: an absent entry is unknown, not proof of absence.

## Comparison and retention

Changed lockfile identities, declared image digests, observation sources or coverage
produce **Recorded environment differs** and suppress Improved/Regressed labels.
Recorded check outcomes remain visible. Equal fingerprints do not prove identical
installed dependencies or equivalent execution. Legacy and unavailable inventories
retain the existing unknown-environment behavior.

These values follow existing output retention and omission rules, receipt binding,
candidate handoff and backup/restore. They do not archive dependency files or images,
promise artifact availability, or change an existing run's operation version.

## How to test

In the live dashboard, manually **Start a sample run** and open **draft → Product
evidence → Draft evaluation → Evaluation details**. The non-coding sample's inventory
includes **Synthetic image · no container**, marked **Declared**, beside observed
runtime/package versions. It is an explicit display fixture, not a real image.
Compare review against draft and expand Evaluation identities to see the same carried
inventory. Reload; old runs retain their original records and are not backfilled.

For Code, configure a selected lockfile and a real host-declared image digest, run a
workflow, and inspect **Recorded validation → Evaluation details** on a validation or
candidate attempt. The lockfile entry identifies the corresponding recorded tree's
blob. Later edits to the worktree do not retarget that evidence. A subsequent
evaluation with changed lockfile/image evidence is not labeled an improvement.

Automated tests use disposable Git repositories, including SHA-1/SHA-256, changed
worktrees, replacement objects, symlinks, missing files, unavailable observations
and inventory bounds. Independent Code consumers validate stored identities and
shared rendering. Non-coding restore and browser checks cover declared-image
preservation, access, comparison, reconnect and mobile layout. No LLM calls are needed.
