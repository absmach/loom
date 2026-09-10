# Objective

Expose the service's existing health information at `/healthz` using its existing
response contract. Inspect the repository implementation, tests, and instructions
before planning. Keep this small change in one task.

## Constraints

- Reuse the existing response helper and preserve `/status` behavior byte-for-byte.
- Use the repository's existing test framework without adding dependencies.
- Commit the implementation and regression tests on the assigned task branch.

## Non-Goals

- Do not add a network server or redesign the response format.
- Do not change the shared health module or repository instructions.

## Acceptance Criteria

- `/healthz` returns exactly the same status and response bytes as `/status` for ready and degraded states.
- Unknown routes retain their current behavior.
- Regression tests cover the new route and `sh verify.sh` passes.

## Requested By

loom-fixture-acceptance

## Autonomy Level

supervised
