# Product evidence inspection

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

D6's first implemented slice adds host-owned facts, checks, text and diff panels for
an exact workflow/step/attempt. The same dashboard contract renders a non-coding
host's draft evaluation and Loom Code's recorded candidate/validation/Git evidence.
The generic engine and execution-result schema are unchanged.

## Host contract and bounds

`attempt_inspection(access, target)` is an optional dashboard resolver callback.
The dashboard calls it only after a successful native read of the selected attempt,
then rechecks that native permission after the callback. The host owns product
artifact permission, redaction and artifact storage. Return promptly on each refresh;
slow extraction should use a host-owned immutable artifact cache, with current access
checked before returning cached content. No callback means no product evidence UI.

Return `{:ok, %{schema_version: 1, target: target, panels: panels}}`. The target has
exactly `workflow_id`, `step_id`, `attempt_id`; a mismatched cached result is rejected.
There are at most six panels with unique 1–64-byte ASCII alphanumeric/underscore/hyphen
IDs and nonblank UTF-8 titles up to 160 bytes. The whole JSON-encoded report, including
identity, is at most 32 KiB. Only these exact field shapes are supported:

| Kind | Fields beyond `id`, `title`, `kind` |
| --- | --- |
| `:facts` | `items`: at most 20 `%{label: string, value: string}` rows |
| `:checks` | `items`: at most 20 `%{label: string, status: :passed \| :failed \| :unknown, detail: string}` rows |
| `:text` / `:diff` | UTF-8 `text` up to 16 KiB and 400 lines, and explicit boolean `truncated` |

Check panels also accept optional `provenance` (nil or the exact bounded
[evaluation provenance map](evaluation-provenance.md)). Omitted metadata stays
Unknown; recorded evaluator, version, candidate fingerprint, source attempt and time
appear in a separate disclosure. Inspection never invents metadata for old reports.

Row labels are nonblank and at most 160 UTF-8 bytes; values are nonblank and at most
1024 bytes; details may be empty and are at most 1024 bytes. Text may be empty. Extra
keys, malformed schemas, unsupported kinds/statuses, duplicate IDs, bad UTF-8 and
oversized payloads fail closed. No HTML, executable renderer, filesystem path or URL
is interpreted from a panel. Facts/checks/text are escaped by HEEx; diffs add only
presentation classes to literal lines. Empty, unknown, partial and unavailable are
separate states. A passed check is recorded evidence, not authorization to approve,
retry or publish a workflow.

Polling re-resolves host access and native attempt visibility. Identity changes,
missing attempts and read revocation remove the previous report. Callback failures
clear it with a generic unavailable message; error details are not rendered. Native
`details` disclosures retain open/closed state across refresh under attempt/panel
IDs and reset for another attempt. Reconnect fetches current evidence; it never
executes workflow or artifact commands. Existing download links remain independent.

## Loom Code adapter

`Loom.Code.Inspection.fetch(instance, context, target, repositories)` uses only the
public SDK. The host supplies a trusted repository catalog keyed by the authorized
context's resource ID, for example `%{"backend" => %{path: "/srv/repos/backend"}}`.
The caller must already authorize source/artifact access; normal workflow read
permission alone is not a product source-disclosure policy.

The adapter accepts version-2 `code.*` operation evidence, projects the exact
available recorded output and preserves missing validation as Unknown. Candidate
commit/tree/base and published branch are facts; validation booleans become check
outcomes; review feedback remains literal text. Omitted or unavailable native output
is not reconstructed from the current worktree. Native read authority and unchanged
attempt evidence are checked again after extraction.

New validation output includes its original evaluator/version, recorded tree, attempt
and time. It survives candidate handoff without being restamped; a mismatched subject
tree makes inspection unavailable. Legacy outputs retain unknown provenance.

When recorded base/tree hashes and a catalog repository are available, one bounded
Git command compares those immutable objects. It never stages files, creates commits,
uses working-tree contents, runs validation/agents, approves or publishes. The git-dir
is pinned to the configured repository's `.git`; this slice supports ordinary
repositories with that directory, not arbitrary linked-worktree gitfiles or bare
repository layouts. External diff, textconv, hooks, color, replacement objects and
interactive prompts are disabled. Missing/pruned objects, unsupported repositories,
invalid UTF-8 and command failure render an unavailable diff while retaining other
recorded evidence. The command allows one second and 8 KiB output; the excerpt also
caps at 200 lines and explicitly marks truncation. Large/binary diffs may be partial
or contain only Git's binary-change summary. No full-artifact availability is inferred.

Small local repositories are qualified. Hosts should cache expensive immutable
extraction by their authorized repository/object identity rather than block every
LiveView poll. Recheck native and product authority on every response. This is not a
remote repository fetcher, arbitrary-path reader, full diff browser, artifact store,
retention policy or measured fleet-scale read profile.

## Qualification and next scope

Dashboard unit tests cover escaping, identity/schema/key validation, panel/row/byte/
line bounds, Unknown, partial content and callback failure. Host tests cover scoped
attempt selection, revocation before/after extraction, invalid cached identities,
passive bookmarks and workspace cleanup. Loom Code uses actual temporary Git
repositories to check recorded diffs after worktree mutation, failed/passed checks,
missing repository evidence and bounded partial diffs.

`python3 scripts/check_code_inspection.py` builds an isolated Mix consumer with both
packages, executes real coding and non-coding workflows and renders them through the
same component. A configured external-diff/textconv canary must remain untouched;
workflow revision/steps and branches remain unchanged. The ordinary browser suite
checks the non-coding panels, keyboard disclosure persistence and mobile layout.
The combined release runner includes this additional stage (28 total).

D6's [approval navigation slice](approval-history.md) now connects waiting gates to
exact candidate attempts and displays retained host decision history separately from
current evaluation. Activity, usage and evaluation provenance/comparison have since
been implemented. Deployers supply product/agent evidence through these shared
contracts. See the [current D6 scope](dashboard-roadmap.md#d6--agent-operations-and-product-extensions)
for the closed profile and separately scoped future extensions.
