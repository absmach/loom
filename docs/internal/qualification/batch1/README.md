# Batch 1 deterministic qualification

Result: **passed** for source fingerprint `7b4c044aa0f5c2eabc4171432f05725968ef6c161362e654bb72a06af67c9af0`.
This is deterministic implementation evidence, not model-based authoring qualification.

- SDK: 6 passed.
- HTTP/recovery/loop contracts: 26 passed, 7 configured PostgreSQL/S6 exclusions.
- Authoring development and deployment: 7 passed.
- Independent worker: 2 passed.
- CLI/MCP protocol and transport: 5 passed.
- Evaluation runner: 2 passed, no model requests.
- Schema freshness/conformance and architecture boundaries passed.

The isolated Compose journey used the released host, independent worker and verified-
TLS PostgreSQL. Coding, document and agentic workflows completed. The agentic workflow
made a bounded repair, consumed a named signal with exact replay, joined child work,
and blocked publication until host-authorized approval. Review-bound staging and
activation published version 2 while the older version remained waiting with its
original definition digest. Activation replay observed the already-active digest.
All **12 worker receipts** were identical after service/worker restart.
Remote journey: 48.399 seconds; runner: 117.717 seconds.
Owned test resources were cleaned up; the existing local stack was not targeted.

Supplementary checks outside this runner: native protocol EUnit 13 passed; pure host
credential/registration/repair-receipt tests 6 passed. The first host-test invocation
lacked required runtime configuration and did not run tests; it was rerun with
`--no-start` and placeholder database configuration (no database connection).

`initial-failure.json` preserves the first run's failure: the acceptance script used
`run` instead of the signal API's declared `id` path field. The tool correctly rejected
it before transport. `preliminary-pass.json` records the corrected passing run before
the final MCP malformed-request checks. `report.json` is the final source-bound run.
Selected logs and JSON outputs are retained beside it; disposable credentials, volumes
and deployment policy files are not retained. Temporary full logs were under
`/tmp/loom-batch1-acceptance-3`.

`model-evaluation-manifest.json` is **prepared, not executed**. Models, billing
approval/cap, owned case fixtures and trusted semantic judges remain unset. Both
independent agent-client trials and AF-09/A4–A6 qualification remain open. No model
completion rate, usability claim or full batch-completion claim follows from this report.

Reproduce with `python3 scripts/check_authoring.py --batch1 --output /tmp/UNIQUE`
after building the host/worker images as described in
[the delivery record](../../../archive/design/authoring-batch1.md).
