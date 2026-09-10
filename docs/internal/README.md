# Internal documentation

Maintainer and design material lives here. Instructions for running Loom belong in
the [user documentation](../README.md).

| Document | Purpose |
| --- | --- |
| [Development](development.md) | Build conventions and where changes belong |
| [Architecture](architecture.md) | OTP applications, supervision, ownership, and storage |
| [Adapters](adapters.md) | Extension contracts, launch options, and result normalization |
| [Testing](testing.md) | Reproduce deterministic, packaging, and live acceptance checks |
| [Validation history](validation.md) | Consolidated results, confirmed fixes, and evidence limits |
| [Product requirements](design/product-requirements.md) | Intended product behavior and scope |
| [Implementation plan](design/implementation-plan.md) | Current progress and remaining acceptance criteria |
| [MCP design](design/mcp.md) | Wire protocol, scope enforcement, lifecycle, and limits |
| [Architecture decisions](decisions/README.md) | Structural decisions and their rationale |

## Keeping documentation useful

- Give each topic one canonical home and link to it from related guides.
- Describe current behavior in user guides; keep implementation details here.
- Keep reproducible commands in Testing and dated outcomes in Validation history.
- Update requirements when product scope changes and the plan when work progresses.
- Record structural decisions as ADRs. Git history retains superseded plans and debug logs.
- Use relative links and update incoming links when moving or renaming a document.
