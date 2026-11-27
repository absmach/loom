# Failure comparison harness

Reproduces the measurements in the [failure comparison draft](../../docs/internal/comparison-draft.md):
one agent (`plan`, `search/0`, `search/1`, `charge`, `answer`) run against a local
provider fixture that counts calls, under three faults the harness injects:

| Scenario | Fault |
| --- | --- |
| A, worker loss | The worker is killed with `SIGKILL` as `charge` arrives, after `plan` and both searches returned. The charge request is dropped. A replacement worker starts at once. |
| B, lost reply after a committed effect | The provider commits `charge`, then the worker is killed before it hears back. A replacement starts at once. |
| C, revoked authority | The starter's access is revoked as `search/0` arrives. The worker stays up. |

Each system runs with its documented defaults (`--mode default`) and with its
recommended idempotency practice (`--mode recommended`: the provider receives an
idempotency key and deduplicates on it).

```sh
python3 scripts/failure_comparison/run.py --system loom --output /tmp/failure-comparison
```

For every run the harness writes `<system>-<scenario>-<mode>.json`, with:

- the per-call request and effect counts at the provider;
- the final run state;
- the time from the fault to the next call that did work;
- the calls made after the fault;
- the full provider log;

and the system's own logs next to it. Run one system at a time; each needs a few
hundred MB to about 1 GB.

| File | Role |
| --- | --- |
| `run.py` | Scenarios, fault injection and results. Systems plug in with `start`, `start_worker`, `submit`, `status`, `revoke` and `describe`. |
| `provider.py` | The provider fixture shared by every system. |
| `loom_host.exs`, `loom_agent.py` | Loom: the service with documented defaults (30 s lease) and the agent as a Python worker. |

Temporal (Python SDK, `temporal server start-dev`) and Hatchet (Python SDK,
`hatchet-lite`) plug in the same way; their adapters are added once their
servers are installed on the machine running the comparison.
