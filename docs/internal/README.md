# Maintainer documentation

Use [the user guides](../README.md) for installation and product operation.
This directory contains current contributor references and stable qualification evidence.

| Document | Owns |
| --- | --- |
| [Architecture](architecture.md) | Implemented components, ownership, request paths and recovery boundaries |
| [Development](development.md) | Toolchain, repository layout, native preview, asset builds and change workflow |
| [Execution accounting and Airlock](execution-accounting.md) | Session/call lifecycles, reservations, usage, product acknowledgement and billing boundaries |
| [Extending operations](adapters.md) | Host operations, authorization, effects and coding adapter boundaries |
| [Testing](testing.md) | Current commands and selection of focused versus qualification checks |
| [Releasing](releasing.md) | Release steps, qualification record, tags and registry publishing |
| [Status and roadmap](roadmap.md) | Shipped scope, open evidence gates and future work |
| [Agent step contract](design/agent-step-contract.md) | Proposed journaled sub-steps, automatic recovery, in-code waits and runtime children |
| [Architecture decisions](decisions/README.md) | Accepted decisions and explicitly superseded records |
| [Qualification evidence](qualification/README.md) | Immutable machine reports, dated candidates and their limits |

The [archive](../archive/README.md) holds completed D/PG/S-series plans, earlier
roadmaps, competitive research, mockups and rollout notes. Do not use their commands,
schema versions or open-task checklists as current instructions.

## Documentation ownership

- User guides describe current behavior and complete tasks. Package references own
  exact API contracts; examples document only setup specific to that example.
- Architecture describes the current implementation. ADRs preserve rationale;
  update their status when implementation or a replacement decision changes it.
- The roadmap is the sole active delivery/status document. Move closed plans and
  superseded proposals into the archive rather than accumulating competing roadmaps.
- Testing owns reproducible commands. Qualification records own dated results;
  preserve original JSON/log evidence and do not relabel old runs as new passes.
- Keep links relative, update incoming links when moving pages, and run
  `python3 scripts/check_docs.py` plus `git diff --check` before submitting doc changes.
- Do not include credentials, local-only paths as required setup, or unqualified
  claims about production capacity or live provider behavior.
