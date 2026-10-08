# Atomic executable boundary parity

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This qualification executes Atomic's legacy jobs and native version-two Loom
workflows with the same recorded OpenCode responses, workspace changes and
verifier command observations. It uses the real generation session, OpenCode
stream parser, verification rules, source bundles, versions, publications,
restores, SQL fences and usage ledger. The Loom side runs through the independent
client, a separate service VM/database, and Atomic's real worker adapter.

It is an offline behavioral comparison. The replay runner does not execute
recorded commands or contact a model provider. It supplies command results to the
actual verifier; it does not prove that a recorded build or browser observation
was truthful. Provider cleanup and costs still need their own live evidence.

The [initial checkpoint](../../internal/qualification/s7-parity/README.md) records eight
synthetic matches and a queued-cancellation difference. The subsequent
[cancellation qualification](../../internal/qualification/s7-cancellation/README.md) closes
that difference and adds worker/service recovery and final drain evidence.

## Run the synthetic regression corpus

From the Loom checkout, with the sibling Atomic checkout and their pinned Mix
dependencies available:

```sh
python3 scripts/export_atomic_history.py scripts/qualification/parity/capture.json \
  --output /tmp/atomic-parity-corpus-new
python3 scripts/check_atomic_parity.py /tmp/atomic-parity-corpus-new/manifest.json \
  --output /tmp/atomic-parity-execution-new
python3 -m unittest discover -s scripts/qualification -p 'test_atomic*.py'
```

Use fresh output directories. The runner owns disposable PostgreSQL, provisions
both databases, starts the Loom service, and removes its container and service
process afterward. It never uses a configured product database. `--atomic`
selects the checkout and `--precommit` adds Atomic's required full checks. Docker
and loopback networking must be available. Build/release qualification should run
serially after this command, to avoid disturbing browser network checks.

The fixture source is explicitly synthetic. `build_fixture.py` regenerates it;
regeneration is not capture of a real provider run. Cases exercise verified
builds, successful and exhausted repairs, conversational no-change, cancellation
before dispatch, resumed conversations, publication/rejection, rollback, restore
and preview-cache synchronization. Resumption restarts the Loom worker and
removes private operation caches between turns. The database and Loom service
remain running in this drill. Previously retained multi-VM service/accounting
recovery drills remain complementary evidence.

## Capture and export contract

A capture JSON has a `cases` list. Each case carries:

- `id`: a bounded alphanumeric/underscore/hyphen name.
- `execution_profile`: `atomic-boundary-v1`.
- `provenance`: `kind` (`recorded_legacy` or `synthetic`), `source_revision`,
  `capture_ref` and `sanitization_review_ref`.
- `scenarios`: the actual supported scenarios covered by the recording.
- `data`: the artifacts described below.

`export_atomic_history.py` packages an already collected, reviewed capture. It
does not read production databases or attach an observer to running jobs. The
execution command also emits `captured-legacy.json`, containing the legacy
observations and exact constructed prompts from its own run; provenance remains
inherited. Replaying a synthetic history through real product code never turns
it into a real-provider history.

The `data` artifacts are JSON:

| Artifact | Contents |
| --- | --- |
| `input` | Prompt, `build`/`plan` mode, optional `require_changes`, follow-up prompt, cancellation flag and ordered actions |
| `workspace_before`, `workspace_after` | Complete maps of source paths to UTF-8 text, with `{{APP_ID}}` as the explicit app identity placeholder |
| `model_tool_history` | Ordered backend calls: exact constructed prompt, reply, source edits/deletions, session/resume identities, raw OpenCode events, conversation checkpoints and usage |
| `verification` | Ordered command observations: exact argv, exit status, output and resulting files; commands are data only |
| `legacy_observation` | Complete semantic observation from the legacy path; mandatory and independently compared for real recordings |
| `provider_usage` | Ordered input/output token observations, required to agree with the call history |
| `conversation_before`, `conversation_after` | For resumed cases, checkpoint file maps containing base64 bytes for `opencode.db` and optional WAL/SHM |

Each backend call can carry `conversation_before` and `conversation_after` in
that same binary-safe encoding. The replay checks the exact pre-call bytes before
returning a response. Real recordings require these checkpoints and raw backend
events. A missing response or mismatched prompt/session/checkpoint fails closed;
there is no live-backend fallback. A synthetic call may use `request_contains`
instead of an exact prompt, but a real recording may not. Exact-prompt replay can
expose prompt-policy differences even when the synthetic scenarios agree.

The current execution profile starts from an existing verified, frontend-only
workspace and uses a fixed fixture account and public access mode. It supports
OpenCode's successful stream response shape, generation/repair and the listed
product actions. It does not yet replay arbitrary account/bootstrap data, model
transport failures, image attachments, other CLI dialects or provider billing
receipts. Capture those as unsupported rather than relabeling or trimming them
to force acceptance. Source files are bounded UTF-8; conversation checkpoints
have separate binary encoding. Generated code is never executed by this profile.

An optional `--replacements private-replacements.json` supplies explicit literal
redactions before artifacts are hashed. The private map is never copied into the
corpus. Paths, symlinks, credential files, JSON duplicate keys, size limits and
hashes are checked. Literal substitutions are not a complete secret scanner;
review the source, prompts, events and binary checkpoints before export. Keep
provenance truthful and retain the review outside the sanitized payload.

## Comparisons and reports

`report.json` binds the manifest hash, observation hash, Atomic source digest,
Loom source digest and pinned dependencies. `differences.txt` gives field paths
for mismatches. The execution directory retains logs, observations and exact
normalized prompts for diagnosis. Treat these outputs as private until reviewed.

The comparator checks source bytes, verified status, version count, assistant
replies, suggestions, conversation identity/bytes/backend, usage facts and
consumption of every recorded call/check. Action observations check actual
publication targets, rollback artifact targets, restored revisions and preview
cache contents. Both paths agreeing is insufficient: final source, declared
scenario outcomes and the recorded legacy oracle are checked independently.

Only explicit nondeterminism is projected out: generated IDs and timestamps are
not compared as product values; app identity uses one named placeholder, and
progress-message batching is omitted. Assistant replies and product outcomes
remain exact. No regex strips arbitrary UUIDs from output. Usage reports are
submitted twice through Atomic's deduplicating ledger API and the resulting
facts are compared; this is not gateway admission or real-cost qualification.

Tool version probes, dependency-presence probes, local configuration writes and
optional screenshot/stat probes have explicitly synthetic infrastructure
responses. A startup screenshot's build is reported unavailable only for its
exact session scratch directory; it does not consume an application verifier
recording. Build/browser verification results consume the ordered recording. Synthetic stop
receipts establish test lifecycle ordering only, never real provider cleanup.

Exit zero means all supplied cases matched within this profile. Missing tapes,
conflicting observations or effects, execution failures and changed source fail
the command. `--require-recorded` additionally rejects incomplete recorded
scenario coverage. A complete matching recorded corpus still requires provenance
review; neither mode enables production routing or removes another acceptance
gate. The existing S7 acceptance command continues to report production blocked.
