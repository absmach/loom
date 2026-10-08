# Candidate patch export

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Loom Code owns `Loom.Code.Artifacts.patch(instance, context, target, repositories)`.
It exports the complete difference between the recorded base and candidate tree
for a completed version-2 `code.candidate` or `code.publish` attempt. This extends
the [generic artifact catalog](artifact-availability.md) without product fields in
the engine or a dashboard dependency in Loom Code.

## Access and extraction

The host first authorizes source/artifact disclosure, resolves authenticated native
context and supplies its trusted repository catalog. The target contains exact
`workflow_id`, `step_id` and `attempt_id`. Repository paths come from the catalog's
`context.scope.resource` entry, never browser parameters or operation output.

Native attempt access is checked before and after extraction, including omitted
results. A denied second read discards the result. Only completed supported
operations qualify. Recorded object identities must be full lowercase Git SHA-1
or SHA-256 hex IDs; recorded validation provenance, when present, must identify the
same tree. Git reads those immutable objects, not the current worktree contents or
index diff. Missing provenance remains legacy/unknown, not an evaluation claim.

Extraction uses the process guard with a two-second deadline and 256 KiB output
cap. External diff/textconv helpers, hooks, filesystem monitors and replacement
objects are disabled. The binary-capable, full-index diff includes deletions, modes,
symlinks and submodule pointers. It does not include submodule repository contents,
untracked files or Git LFS object payloads. The ordinary configured repository's
`.git` layout is supported; other layouts and missing objects fail closed.

The result is `{:ok, %{bytes: ..., filename: ..., content_type: ..., byte_size: ...,
sha256: ...}}`. The filename uses only the recorded tree ID; size and SHA-256 cover
the exact returned bytes. An unchanged tree produces a valid zero-byte export.
Oversized patches or publicly omitted attempt output return `{:error, :omitted}`
without partial bytes. Denied/missing evidence, failed or timed-out extraction and
non-UTF-8 text output return `{:error, :unavailable}`. Binary files encoded by Git's
binary patch format are supported; the process runner's non-UTF-8 placeholder is
never returned as a downloadable patch.

## Host integration

After authorizing artifact disclosure, call the helper in `artifact_links/2` and
map a successful result to the existing generic contract:

```elixir
{:ok, patch} = Loom.Code.Artifacts.patch(instance, context, target, repositories)
{:ok, [%{
  label: "Candidate patch",
  path: authorized_host_download_path(target),
  byte_size: patch.byte_size,
  sha256: patch.sha256
}]}
```

Use the host's root-local download route, binding all three target IDs. An authorized
omitted result may map to `%{label: "Candidate patch", status: :omitted}` with no
path or checksum. Propagate unavailable/denied results as catalog errors; they must
not reveal metadata. A production callback must handle every result, not pattern
match only the success shown above.

The download handler must resolve the current session, authorize source disclosure
again, call the helper again and return its bytes as an attachment with
`private, no-store`, `nosniff`, its content type and optionally `X-Content-SHA256`.
Saved links grant no authority. Reuse neither previous authorization nor cached
bytes after revocation. Error responses should be generic and omit checksums.
The helper does not install an HTTP route or choose a host's authorization policy.

Patch generation is a read, not approval, publication or an instruction to apply
untrusted changes. Repository Git attributes/configuration and future Git versions
can change the generated representation; compare current metadata with the current
download. The checksum identifies bytes, not authorship or evaluation success.

## Retention and testing

This is export, not archival. Native backup/restore alone does not restore Git
objects. Keep the product repository and retained attempt evidence together to
regenerate exports. Worktree edits cannot substitute different candidate content;
Git object pruning, repository removal or native evidence omission can make an
export unavailable. No storage service, automatic pinning, cleanup or expiry worker
is introduced.

From the repository root, run:

```sh
python3 scripts/check_code_inspection.py --artifacts-dir /tmp/loom-patch-check
cat /tmp/loom-patch-check/codex/candidate.patch
cat /tmp/loom-patch-check/codex/candidate-patch.json
sha256sum /tmp/loom-patch-check/codex/candidate.patch
wc -c /tmp/loom-patch-check/codex/candidate.patch
```

Choose a new output directory each time. Codex, Claude and OpenCode fixtures are local
deterministic programs, not live models. The check creates isolated workflows and
repositories, applies each export to a fresh base checkout and verifies the resulting
tree ID. It also renders the existing artifact card/File details and checks current
native and product access. Unit tests cover binary files, modes, symlinks, deletion,
empty output, overflow, native omission, invalid targets, replacement objects,
disabled helpers and revocation between native reads.

In a coding host that wires the callback and route above, open the completed
**candidate** attempt, then **Artifacts → Candidate patch / File details**. The
existing non-coding preview continues to expose its Execution report JSON; it does
not create coding workflows or install this route automatically.
