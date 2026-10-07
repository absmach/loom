# Deterministic authoring operations

Engine-independent source and public contracts shared by the development scaffolds
and Compose sample worker. Six operations cover coding and document workflows,
parallel composition and gated fixture publication. No operation calls a provider,
executes generated code or publishes to an external destination.

`priv/operation.ex` is compiled into this package and copied into fresh consumer
scaffolds with a consumer-owned module name. `SampleWorker.Operation` wraps these
results with durable receipt writes and receipt-only recovery. Fixture tests run
through the public SDK; the deployed worker depends only on `loom_client` plus this
pure example package. See [authoring](../../docs/authoring.md).
