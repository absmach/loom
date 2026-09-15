# Architecture decisions

This directory records decisions that materially affect Loom's structure or long-term development.
Decision records explain why a choice was made; current behavior belongs in the operator and architecture
guides.

## Index

- [ADR 0001: Keep the terminal UI as a separate umbrella application](0001-terminal-ui-application.md)
- [ADR 0003: Build standalone Loom first](0003-standalone-erlang-first.md)
- [ADR 0004: Separate the Loom engine from clients and execution adapters](0004-embedded-engine-and-public-interfaces.md)

ADR 0002 was withdrawn with the external-service migration. Its proposal remains in Git history;
ADR 0003 records the replacement decision.

## Format

New records should use the next four-digit number and contain:

- status and date;
- context;
- decision;
- consequences, including tradeoffs;
- alternatives considered when useful.

Accepted records are not silently rewritten when a decision changes. Add a new record and mark the old
one superseded.
