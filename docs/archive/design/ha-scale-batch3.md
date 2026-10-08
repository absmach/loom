# Batch 3 — coordinator HA and expanded scale

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Status: **implemented and qualified for the bounded two-candidate, single-primary
profile**. The declared ten-minute acceptance run and all nine failure/recovery
scenarios passed. Physical-host and database redundancy remain deployment boundaries.

## Implementation

`Loom.Server.HA` adds opt-in active/standby candidacy around `Loom.Server.Host`.
Only a successful native PostgreSQL lock owner runs an instance and HTTP listener.
The listener now waits for native recovery. Candidate probes cannot grant ownership,
steal a session or reset admission. Failed or stalled startup runs in a bounded
helper; parent death also kills a blocked helper. A local registration prevents
candidates from sharing a pool identity. Host cleanup remains with its own supervisor.

The execution profile requires remote workers with reattachment. Existing receipt,
usage reservation, effect identity and uncertain-execution semantics remain intact.
No storage schema change or new distributed consensus service is introduced. The
packaged service fixture opts in with `LOOM_HA=true`, while the existing dashboard
Compose stack remains its prior single-coordinator deployment.

[ADR 0013](../../internal/decisions/0013-coordinator-failover.md) declares the supported topology,
clock assumptions, upgrade/rollback procedure and thresholds. The public
[HA guide](../../high-availability.md) provides configuration and operational steps.

## Acceptance profile

The runner starts two separate BEAM processes with independent TCP fault proxies,
against one owned PostgreSQL 18 container on SSD-backed storage. Each candidate has
8 pooled connections and a dedicated owner; the database allows 32 connections so
a replacement can start while a partitioned old pool times out. Each BEAM has four
schedulers. This is process/network-proxy qualification on one physical machine,
not evidence of separate physical failure domains or a production load balancer.

Failure drills cover simultaneous candidacy, active-process death, one candidate's
database partition, a black hole, a frozen old owner, database outage/return, standby
restart, drain-preserving takeover and recovery after the larger history. In-flight
work retains its workflow/claim; duplicate completion and usage receipts replay.
A retained stale epoch/session is also submitted through a fresh healthy connection
with a live borrower, proving SQL fencing independently of local fail-stop.

The sustained profile has two application scopes, 8 concurrent clients and 10,240
imported usage-history rows in bounded 512-row batches. It runs for at least 600
seconds and must complete at least 1,024 workflows, exceed 2 workflows/second, keep
request p95 below 2 seconds and retain less than 256 MiB of additional BEAM memory
after collection. Every sampled minute must show progress in both applications.
Each workflow exercises command replay, isolated reads, claim/start, reserved usage,
usage-capture replay and completion replay. A separate SQLite receipt ledger records
effects; engine accounting must reconcile exactly and hold no attempts afterward.

Run only against the runner's owned resources:

```sh
python3 scripts/check_ha_scale.py --output /tmp/loom-ha-scale-qualification
```

`--seconds` below 600 is diagnostic only and cannot satisfy acceptance. The runner
retains failures, fingerprints the source, inventories hardware/database settings,
and removes its own processes, proxies and PostgreSQL data. It never contacts a
provider or modifies the user's running stack.

## Measured result

[Retained acceptance report](../../internal/qualification/batch3/integration-report.json),
[scale result](../../internal/qualification/batch3/scale-result.json) and
[every measured request latency](../../internal/qualification/batch3/request-latencies.json.gz)
record the final candidate. Source fingerprints matched before and after the run;
owned processes, proxies, database container and data were cleaned up successfully.

| Measurement | Result | Declared gate |
| --- | --- | --- |
| Sustained duration | 601.17 seconds | At least 600 seconds |
| Completed load workflows | 2,273 | At least 1,024 |
| Throughput | 3.78 workflows/second | At least 2/second |
| Measured HTTP requests | 43,428 | Every load request retained |
| Request p95 | 164.02 ms | Below 2,000 ms |
| Retained BEAM memory growth after GC | 93.79 MiB | Below 256 MiB |
| Application progress | Both scopes in all 10 minute samples | No sampled starvation |
| Duplicate effects / charges / cross-scope reads | 0 / 0 / 0 | Zero |
| Held attempts after settlement | 0 | Zero |

Load completions were 1,135 in application A and 1,138 in B. The accounting totals
also include five preceding failure-drill workflows in A and 5,120 imported usage
rows per application. A further workflow verified recovery after the load.

| Failure drill | Measured takeover |
| --- | --- |
| Active process killed | 0.880 seconds |
| Active database path disconnected | 1.061 seconds |
| Active database path black-holed | 1.928 seconds |
| Frozen owner, old database session terminated | 1.462 seconds |
| Active process killed after larger history | 1.210 seconds |

Every measured takeover was below the declared 15-second threshold. Simultaneous
startup, database outage/return, standby restart and durable drain preservation also
passed. Epochs advanced from 1 through 8. The frozen owner's stale write was rejected
by the SQL fence over a healthy independent connection. Black-hole timing includes
the fixture owner's watchdog closing its socket; it is not a promise for a database
backend whose disconnect cannot be detected.

Hardware: Intel Core Ultra 9 185H, 22 logical CPUs, 33.23 GB host memory, NVMe SSD
and ext4. The PostgreSQL 18.6 container had a 2 GiB memory limit, 256 MiB shared
buffers, 8 MiB work memory, 32 connections and synchronous durable writes. CPU was
not pinned; each BEAM used four schedulers. The host was shared with other work.
Inventory and exact image/source fingerprints are retained with the report.

The focused stalled-startup/parent-death/redaction test, architecture boundary,
formatting and whitespace checks passed. The production `service_host` release also
built successfully. These checks did not deploy or restart the user's stack.

## Diagnostic findings

Pre-acceptance diagnostics exposed and corrected fixture/lifecycle issues:

- Call-usage reservations require an explicit instance accounting budget.
- The old 16-connection fixture could not accommodate both eight-connection pools
  during a black hole. The topology now explicitly reserves 32 connections;
  throughput, latency, memory and takeover thresholds were not relaxed.
- Existing fail-stop can remove a frozen owner's pool before a late write is tried.
  The stale-epoch assertion now uses an independent healthy connection and live
  borrower to isolate the database fence.
- Historical import batches are limited to 4,096 rows; the larger history is loaded
  through multiple 512-row batches without changing that public limit.
- The stalled-startup test now synchronizes on the actual accepted socket and treats
  fixture socket closure as cleanup, so it verifies the intended blocked-IO case.
- The first full load attempt was stopped after its first minute fell below target.
  Its new TCP proxy omitted `TCP_NODELAY`, unlike the existing qualification proxy.
  The proxy was corrected and measurement restarted with unchanged thresholds;
  the interrupted attempt remains failed evidence.

The [evidence index](../../internal/qualification/batch3/README.md) retains all six unsuccessful
diagnostics and the interrupted first acceptance attempt alongside the passing run.

HA startup cleanup does not delete a pool by name: a failed candidate must not
remove another host's resource. Parent-death monitoring also covers a helper blocked
inside database IO. The lifecycle unit test checks inspectability and helper death.

## Remaining boundaries

PostgreSQL remains a single authoritative primary. Replica promotion, lossless
replication and fencing of an old database primary require independently qualified
infrastructure. Neither two HTTP endpoints nor two same-host BEAM processes prove
host-level redundancy. Database restore still requires stopping all candidates and
reconciling against the independent recovery authority. Incompatible rolling upgrades
are excluded. This is a ten-minute operating envelope, not a multi-day soak or a
claim of arbitrary history/throughput capacity.
