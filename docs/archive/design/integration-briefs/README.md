# Original product integration briefs

These files preserve the two implementation briefs supplied by the user during
the architecture discussion on 2026-09-16. Their contents are unchanged from the
attachments; they are source requirements, not claims of completed integration.

- [Lydian integration brief](lydian.md)
- [Synth integration requirements](synth.md), dated 2026-09-15

Synth's relative links refer to paths in the Synth repository where the brief
originated. They are retained verbatim and are not links into this Loom checkout.
Implementation observations in both briefs describe their original source review;
they do not substitute for current verification or the required acceptance tests.

The [Loom product architecture](../loom-product.md) records the subsequent agreed
scope, including the SDK/dashboard and deferred remote deployment. The
[embedded integration plan](../embedded-loom.md) combines shared engineering
requirements and qualification milestones. Later accepted decisions take precedence
over delivery suggestions in these original briefs.

The original briefs were followed first by a Mnesia decision, then by
[ADR 0011](../../../internal/decisions/0011-postgresql-single-durable-store.md): **PostgreSQL is
now Loom's only durable runtime**. The original text remains unchanged for
provenance. [ADR 0012](../../../internal/decisions/0012-atomic-as-loom-service-client.md) also
selects service APIs for Atomic rather than embedded coordination. Product-effect
receipts still belong in the database that commits the corresponding product mutation.
