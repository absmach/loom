# D2 qualification — 2026-09-17

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

D2 is complete for bounded execution evidence and live activity. D3 atomic
transitions/recovery has not started. This record distinguishes implemented
contracts, repeatable offline checks and the explicitly selected live CLI run.

## Acceptance matrix

| Requirement | Implementation and evidence |
| --- | --- |
| Inspect an attempt | Authorized `Loom.attempt/5`; exact persisted input and correlated output, timing/status, latest-attempt timeline, omission digests. Native, SDK and LiveView tests cover missing/null/oversized values and foreign attempts. |
| Find failures and search logs | Failure details, literal excerpt search and text/level filters over retained activity. Browser checks preserve selection and filters across reload. |
| Stream real output | A Python subprocess emits 12 records before completion through line framing, native redaction/storage and the LiveView. All 12 survive browser reconnect without duplicate sequences. |
| Pause, follow and catch up | Paused entries/cursor remain frozen; authorization and retention metadata refresh. Resume reads after the cursor; a remount reconstructs retained history and preserves URL mode/filters. |
| Bound abusive producers | Native capture accepts at most 1024 records per attempt and retains 64; record/text limits are 4096/2048 bytes. Tests attempt 1025 appends and verify the retained sequence range. Oversized partial lines are discarded without retaining their tails. Process output/time limits terminate abusive commands. |
| Bound consumers | SDK subscriptions allow one unacknowledged page. UI windows retain at most 64 deduplicated entries, including after an 80-record burst. Native queries report gaps, capture limits and invalid future cursors. |
| Redact before storage | Synchronous host redaction precedes writes. Native tests cover drop/error/invalid-return behavior; synthetic secrets are absent from stored/queryable/browser activity. Providers emit only fixed public labels; raw reasoning, prompts, arguments, tool output and errors are excluded. |
| Scope reads and writes | Callback ownership/lifetime, append authority, workflow/step/attempt identity, read revocation and subscription shutdown are tested. Browser parameters cannot supply actor/instance authority. |
| Link artifacts | Optional bounded host catalogs and authenticated local routes. Saved links recheck native attempt access and artifact permission; mismatched identities and revoked access fail. Keyboard download verifies JSON report identity/content. |
| Preserve retained evidence | Mnesia reopen keeps acknowledged redacted activity. Browser disconnects do not stop work. This does not assert atomic workflow transitions or automatic recovery. |
| Qualify adapters | Offline subprocess fixtures cover the five provider profiles below, large/split JSON envelopes, final selection and errors. The live Codex workflow passes all three agent stages through Loom Code, native execution and SDK activity queries. |
| Ship embeddable packages | Isolated path/pinned-Git SDK consumers, two Mnesia release boots, dashboard release with source assets removed, and Loom Code production release pass. |

## Provider boundary

Installed CLI help/version was inspected; those version numbers do not imply live
qualification. Offline fixtures launch a Python executable through the real process
guard using each profile's argv and synthetic provider-shaped NDJSON. They never
contact providers. All profiles emit host-derived `agent.started` and completion or
failure labels, even if no recognized provider event arrives.

| Provider | Inspected CLI | Stream and public selection | Qualification |
| --- | --- | --- | --- |
| Codex | 0.153.4 | `exec --json`; thread/turn lifecycle and allowlisted completed/started items; final agent message plus turn completion | Offline contracts and live plan/code/review |
| Claude Code | 2.1.126 | Verbose `stream-json`; session, public message/tool labels and final result; permission denials/errors reject success | Offline contracts only |
| OpenCode | 1.18.14 | `run --format json`; step/text/tool labels, warning on tool errors, final text plus stop marker | Offline contracts only |
| Mistral Vibe | 2.24.5 | `--output streaming`; completed public message/effect entries; final assistant text blocks | Offline contracts only |
| Antigravity | 1.1.28 | `stream-json`; session and completed public response/tool steps; nested terminal result | Offline contracts only |

Wire-format references: [Codex non-interactive mode](https://learn.chatgpt.com/docs/non-interactive-mode),
[Claude headless mode](https://code.claude.com/docs/en/headless),
[OpenCode CLI](https://opencode.ai/docs/cli/) and its
[1.18.14 event emitter](https://github.com/anomalyco/opencode/blob/v1.18.14/packages/opencode/src/cli/cmd/run.ts),
[Vibe programmatic output](https://github.com/mistralai/mistral-vibe/blob/main/vibe/cli/programmatic.py)
(also checked against installed 2.24.5 source), and
[Antigravity headless mode](https://antigravity.google/docs/cli/headless/).
Unknown events and reasoning-only messages produce no provider activity. This is
not full transcript, tool-argument, token-cost or model-reasoning observability.

Structured envelope framing permits up to 65536 bytes before public-field selection;
native activity records remain small. Plain validation log framing still defaults
to 2048 bytes. CLI process output remains bounded to 65536 bytes total, so large
provider sessions can hit the output limit and become uncertain. Nonzero exits,
timeouts and output-limit errors return only reason/exit status, not raw captured
stdout/stderr. Provider final selection cannot substitute an earlier valid message
for a later invalid final response. Custom `:command` retains its prior contract.

## Live Codex CLI result

The user selected the local Codex CLI and prohibited separate API billing. The
qualification used the existing ChatGPT login, removed API-key variables within
the fixture process, and selected ephemeral sessions without user configuration
overrides. No direct LLM API integration was used. Three CLI invocations planned,
changed `value.txt` from `initial` to `good`, and reviewed the validated change in a
disposable repository. No extra live providers were invoked.

| Stage | Stored records | Provider activity observed while running | Cursor reconnect matched |
| --- | ---: | --- | --- |
| Plan | 9 | Yes | Yes |
| Code | 13 | Yes | Yes |
| Validation | 1 | Not a provider stage | Yes |
| Review | 9 | Yes | Yes |

Every queried record had host redaction applied. The validation record contained
`[REDACTED]` instead of the synthetic secret. The run reached `waiting_for_approval`;
the original `main` commit was unchanged. Nothing was approved, published or pushed.
The live run qualified the adapter-to-engine-to-SDK path; the browser path was
qualified separately with the deterministic subprocess using the same activity API.

Reproduce explicitly from `packages/loom_code`:

```sh
mix run scripts/qualify_d2_cli.exs --codex-chatgpt
```

This uses existing CLI account quota, never runs under ordinary `mix test`, and
retains a disposable repository plus sanitized `qualification.json`. The captured
final run is `/tmp/loom-d2-cli-1789660799242090832/qualification.json`. An earlier
three-turn pass also succeeded; both used the same CLI login and no API-key billing.

## Limits outside D2

- Limits are per attempt. There is no fleet-wide storage quota, time-based deletion,
  sustained-load benchmark or cluster-failover qualification.
- Hosts own redaction and artifact bytes/retention. Legacy input/output/log values
  are not retroactively redacted. Artifact links do not expose omitted full outputs.
- Only the selected Codex version was run live. Other provider versions/accounts,
  model quality, long sessions and all tool variants require further qualification.
- Input/output inspection remains bounded; paused windows are not durable history.
  Native workflow transitions still use split writes; restart suspends unfinished
  work. Reconciliation, retries/resume and atomic guarantees belong to D3.
- Competitive documentation was reviewed in the roadmap. No competitor throughput,
  latency or recovery comparison was measured, and no parity claim is made.
