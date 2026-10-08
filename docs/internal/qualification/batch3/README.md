# Batch 3 retained qualification evidence

The [batch record](../../../archive/design/ha-scale-batch3.md) describes the supported topology,
workload, thresholds and limits. Reproduce from the repository root with:

```sh
python3 scripts/check_ha_scale.py --output /tmp/loom-ha-scale-qualification
```

The acceptance report records the exact source SHA-256 and the base Git revision
at measurement time. Code must remain unchanged during the run; documentation and
retained results are added afterward. A sub-600-second run is diagnostic only.

- [integration-report.json](integration-report.json): passing fault drills, scale,
  inventory, source identity and cleanup.
- [scale-result.json](scale-result.json): workload counts, thresholds, memory,
  latency and every minute sample before the final recovery drill.
- [request-latencies.json.gz](request-latencies.json.gz): every load-request duration
  in milliseconds, in observation order.
- The adjacent `.log` files retain the passing run's sanitized build, unit,
  inventory and database-administration output.
- [final-checks.json](final-checks.json): release build and static checks.

The earlier `diagnostic*-report.json` files preserve unsuccessful setup/fault checks.
`acceptance-report.json` preserves the first full attempt, intentionally interrupted
after its first load sample because the fault proxy omitted TCP no-delay. None of
these reports is a passing acceptance result. The batch record explains the fixes.

Raw process crash logs and the synthetic effect database remain in the local output
directory rather than this repository. Retained reports contain sanitized failure
classes; runtime credentials and environment files are never published.
