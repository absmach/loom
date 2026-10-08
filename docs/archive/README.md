# Historical documents

These files preserve completed plans, superseded designs and dated qualification
narratives. They are not current setup instructions or an active backlog. Start
with the [current documentation](../README.md), [maintainer guides](../internal/README.md)
or the single [current status and roadmap](../internal/roadmap.md).

Raw machine reports, fixture corpora and failure evidence remain under
[qualification](../internal/qualification/README.md) so their bytes and replay paths
remain stable. Moving a narrative does not turn its original measurements into
current release evidence. Tagged [release notes](../releases/v0.1.0.md) retain their
original scope.

## Collections

- [Design and delivery plans](design/README.md): completed feature plans, old roadmaps,
  dashboard mockups and integration briefs.
- [Retired architecture decisions](decisions/README.md).
- Qualification narratives below: dated engine, database and host checkpoints.

## Qualification narratives

- [D2 qualification — 2026-09-17](d2-qualification.md)
- [D3 qualification and supported recovery profile](d3-qualification.md)
- [D4 qualification](d4-qualification.md)
- [D5 qualification](d5-qualification.md)
- [D6 qualification](d6-qualification.md)
- [PG-1 qualification — PostgreSQL foundation](pg1-qualification.md)
- [PG-2 — Transactional PostgreSQL store and ownership](pg2-qualification.md)
- [PG-3 accounting and correction receipt queries](pg3-accounting.md)
- [PG-3 authorization and transaction retries](pg3-authorization.md)
- [PG-3 cold workflow recovery](pg3-fresh-vm.md)
- [PG-3: initial engine and SDK integration](pg3-integration.md)
- [PG-3: unavailable primary and uncertain command replies](pg3-outages.md)
- [PG-3: public payloads and private record limits](pg3-payloads.md)
- [PG-3 indexed retry and reconciliation discovery](pg3-pending-work.md)
- [PG-3 engine and SDK qualification](pg3-qualification.md)
- [PG-3 operational query audit](pg3-query-audit.md)
- [PG-4: PostgreSQL dashboard host integration](pg4-dashboard-host.md)
- [PG-4: PostgreSQL host effect receipts](pg4-effects.md)
- [PG-4: PostgreSQL embedded host and package consumers](pg4-embedded-host.md)
- [PG-4: PostgreSQL durable outbox](pg4-outbox.md)
- [PG-4: durable PostgreSQL receiver identity](pg4-receiver-identity.md)
- [PG-4: PostgreSQL remote host integration](pg4-remote-host.md)
- [PG-5: resumable inactive-target archive staging](pg5-archive-staging.md)
- [PG-5 read-only engine preflight](pg5-engine-preflight.md)
- [PG-5 final verification, activation and rehearsal](pg5-migration-rehearsal.md)
- [PG-5 native SQL projection checkpoint](pg5-native-projection.md)
- [PG-5: pinned offline export checkpoint](pg5-offline-export.md)
- [Proposed PG-6 query projection change](pg6-query-projection-proposal.md)
- [PG-6 PostgreSQL release qualification](pg6-release-qualification.md)
- [PG-7 fresh PostgreSQL preview rollout](pg7-fresh-rollout.md)
- [PG-8 Mnesia removal](pg8-mnesia-removal.md)
- [PostgreSQL operations and recovery](postgres-operations.md)
- [Packaged service and remote-worker qualification](service-worker-qualification.md)
- [Validation history](validation.md)

## Archive policy

Preserve useful decisions and evidence; remove duplicate instructions from active
guides. Historical milestone names are retained for correlating reports with code
and Git history. Do not follow their obsolete launch, migration or cleanup commands
against a current environment. Verbatim external integration briefs remain quoted
source material, not promises that those integrations shipped.
