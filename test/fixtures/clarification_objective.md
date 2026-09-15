# Objective

Record the correct retry limit for the nightly sync job in `retry_limit.txt`
and document the choice in `CHANGELOG.md`.

## Constraints

- This repository's retry policy: jobs that only sync data within a single
  geographic region use the standard retry limit of 3 attempts for
  transient network errors. Jobs that sync across multiple regions use the
  extended retry limit of 5 attempts, because cross-region links are less
  reliable.
- The nightly sync job in this repository only syncs data within a single
  region.
- Before writing `retry_limit.txt`, ask one blocking clarification question
  addressed to the planner (recipient: planner) confirming which retry
  limit (3 or 5) applies to this job given the policy stated above, using
  the `loom_ask_question` tool with `blocking: true` and
  `idempotency_key: "retry-limit-policy"`. Wait for the answer before
  writing the file; do not guess.
- Write the confirmed retry limit as a bare integer, with no other
  characters, to `retry_limit.txt`.
- Add a line to `CHANGELOG.md` in the form `Retry limit set to N per
  single-region policy.` where `N` is the confirmed integer.
- Do not modify `README.md` or `verify.sh`.
- The plan must contain exactly one coding task; do not split the work into
  multiple tasks.
- Commit the completed changes on the task branch.

## Non-Goals

- Do not implement the sync job itself; only record its retry limit.
- Do not add dependencies, generated files, or additional features.

## Suggested Decomposition

- Use one task that asks the required clarification question addressed to
  the planner, writes `retry_limit.txt` and `CHANGELOG.md` once the answer
  is confirmed, runs `sh verify.sh`, and commits both files.

## Acceptance Criteria

- A blocking clarification question addressed to the planner was asked and
  answered before `retry_limit.txt` was written.
- `retry_limit.txt` contains exactly the retry limit confirmed by that
  answer, as a bare integer.
- `CHANGELOG.md` documents that number.
- `sh verify.sh` exits successfully.
- The task changes are committed and merged into `main` after Supervised
  approval.

## Requested By

loom-maintainers

## Autonomy Level

supervised
