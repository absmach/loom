# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Workflow definitions in code: build a workflow-v1 definition next to its
handlers, check it, and write the JSON a Loom host or dev server loads.

    from loom_worker.definitions import Workflow

    research = (
        Workflow("research", "1", input_schema={"type": "object", "required": ["topic"]})
        .operation("plan", "agent.plan", "1", retry={"max_attempts": 3})
        .wait("approval", "approved", timeout_ms=86_400_000, after="plan", on_timeout="continue")
        .operation("write", "agent.write", "1", after="approval")
    )
    research.save("workflows/")                        # workflows/research-1.json
    report = research.validate(client)                 # the server's checks, with its catalogue

Each step method takes the step's ID first, ``after`` (a step ID or a list) for its
dependencies, and any other workflow-v1 field of that step kind as a keyword
(``run_if``, ``retry``, ``output_schema``, ``timeout_ms``, ``placement``, ...). Nested
definitions (``child``, ``map``, an operation's ``spawn``) may be ``Workflow``
objects. Definitions are deployment configuration: Loom loads them at startup and
never accepts them over its API, so changing one means a new
``definition_version``. ``python -m loom_worker.definitions MODULE DIR`` writes
every ``Workflow`` a module defines.
"""

import json
import os
import re
import sys
from typing import Any, Dict, Iterable, List, Optional, Sequence, Union

After = Union[None, str, Sequence[str]]

#: Limits used when a definition sets none; ``limits=`` overrides any of them.
DEFAULT_LIMITS = {"max_steps": 64, "max_attempts": 3, "max_duration_ms": 86_400_000,
                  "max_output_bytes": 65_536, "max_cost_microunits": 0}


class Workflow:
    """A workflow-v1 definition. ``options`` are its other top-level fields:
    ``description``, ``input_schema``, ``flow``, ``cancel_on``, ``on_failure``,
    ``admission_policy``, ``sticky``, ``versioning``."""

    def __init__(self, name: str, definition_version: str, policy_version: str = "1",
                 limits: Optional[Dict[str, int]] = None, **options: Any):
        self.name = name
        self.definition_version = definition_version
        self.policy_version = policy_version
        self.limits = {**DEFAULT_LIMITS, **(limits or {})}
        self.options = options
        self.steps: List[Dict[str, Any]] = []

    # Steps -----------------------------------------------------------------

    def operation(self, step_id: str, operation: str, version: str, input: Any = None,
                  after: After = None, **options: Any) -> "Workflow":
        """Run a registered operation (a worker's handler). ``input`` is the step's
        static input; the handler also gets the run input and its dependencies'
        outputs."""
        return self._step(step_id, "operation", after, operation=operation, operation_version=version,
                          input={} if input is None else input, **options)

    def wait(self, step_id: str, signal_name: str, timeout_ms: int, after: After = None, **options: Any) -> "Workflow":
        """Wait for a signal (``on_timeout="continue"`` outputs ``{"timed_out": true}``)."""
        return self._step(step_id, "wait", after, signal_name=signal_name, timeout_ms=timeout_ms, **options)

    def sleep(self, step_id: str, duration_ms: int, after: After = None, **options: Any) -> "Workflow":
        """Pause without a worker."""
        return self._step(step_id, "sleep", after, duration_ms=duration_ms, **options)

    def gate(self, step_id: str, policy: str, after: After = None, **options: Any) -> "Workflow":
        """An approval gate decided by an authorized reviewer under the named ``policy``."""
        return self._step(step_id, "gate", after, policy=policy, **options)

    def child(self, step_id: str, definition: Union["Workflow", Dict[str, Any]], input: Any = None,
              after: After = None, **options: Any) -> "Workflow":
        """Run another definition as a child run and wait for it."""
        return self._step(step_id, "child", after, definition=definition, input={} if input is None else input,
                          **options)

    def map(self, step_id: str, over: Dict[str, Any], definition: Union["Workflow", Dict[str, Any]],
            max_items: int, after: After = None, **options: Any) -> "Workflow":
        """Run ``definition`` once per item of a list (``over``: the dependency
        ``step`` and the ``path`` to the list in its output)."""
        return self._step(step_id, "map", after, over=over, definition=definition, max_items=max_items, **options)

    def loop(self, step_id: str, generate: Dict[str, Any], verify: Dict[str, Any], max_iterations: int,
             max_no_progress: int, after: After = None, **options: Any) -> "Workflow":
        """Generate and verify until the verifier is satisfied."""
        return self._step(step_id, "loop", after, generate=generate, verify=verify,
                          max_iterations=max_iterations, max_no_progress=max_no_progress, **options)

    def service(self, step_id: str, service: str, after: After = None, **options: Any) -> "Workflow":
        """Call a workflow another team exposes as a service."""
        return self._step(step_id, "service", after, service=service, **options)

    def _step(self, step_id: str, kind: str, after: After, **fields: Any) -> "Workflow":
        if any(s["id"] == step_id for s in self.steps):
            raise ValueError(f"step {step_id!r} is already defined")
        dependencies = [] if after is None else [after] if isinstance(after, str) else list(after)
        self.steps.append({"id": step_id, "kind": kind, "dependencies": dependencies,
                           **{k: v for k, v in fields.items() if v is not None}})
        return self

    # Output ----------------------------------------------------------------

    def to_dict(self) -> Dict[str, Any]:
        """The workflow-v1 definition. Checks step IDs and dependencies here; the
        server checks the rest (``validate``)."""
        ids = [s["id"] for s in self.steps]
        if not ids:
            raise ValueError(f"workflow {self.name!r} has no steps")
        for step in self.steps:
            for dependency in step["dependencies"]:
                if dependency not in ids:
                    raise ValueError(f"step {step['id']!r} depends on unknown step {dependency!r}")
        _acyclic(self.steps)
        definition = {"schema_version": 1, "name": self.name, "definition_version": self.definition_version,
                      "policy_version": self.policy_version, "limits": dict(self.limits),
                      **{k: v for k, v in self.options.items() if v is not None},
                      "steps": self.steps}
        return _plain(definition)

    def to_json(self) -> str:
        """Compact JSON with sorted keys: the same definition always gives the same text."""
        return json.dumps(self.to_dict(), separators=(",", ":"), ensure_ascii=False, sort_keys=True)

    @property
    def filename(self) -> str:
        return f"{_safe(self.name)}-{_safe(self.definition_version)}.json"

    def save(self, directory: str) -> str:
        """Write the definition to ``directory`` as ``<name>-<version>.json``; returns the path."""
        os.makedirs(directory, exist_ok=True)
        path = os.path.join(directory, self.filename)
        data = json.dumps(self.to_dict(), indent=2, ensure_ascii=False, sort_keys=True) + "\n"
        with open(path, "w", encoding="utf-8") as out:
            out.write(data)
        return path

    def validate(self, client: Any) -> Dict[str, Any]:
        """The server's validation report (``valid``, ``diagnostics``,
        ``definition_digest``): structure, and the operations it can see."""
        return client.post("/v1/authoring/validate", {"definition": self.to_dict()})


def export(workflows: Iterable[Workflow], directory: str, operations: Optional[Dict[str, Any]] = None) -> List[str]:
    """Write every workflow to ``directory`` (two with the same name and version is
    an error). ``operations`` (``{"agent.plan@1": {"effect": "billable"}}``) is
    written as the dev server's ``operations.json``."""
    seen: Dict[str, Workflow] = {}
    paths = []
    for workflow in workflows:
        if workflow.filename in seen:
            raise ValueError(f"two workflows are {workflow.name}@{workflow.definition_version}")
        seen[workflow.filename] = workflow
        paths.append(workflow.save(directory))
    if operations:
        path = os.path.join(directory, "operations.json")
        with open(path, "w", encoding="utf-8") as out:
            out.write(json.dumps(operations, indent=2, sort_keys=True) + "\n")
        paths.append(path)
    return paths


def _plain(value: Any) -> Any:
    """Nested Workflow objects become their definitions; tuples become lists."""
    if isinstance(value, Workflow):
        return value.to_dict()
    if isinstance(value, dict):
        return {k: _plain(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_plain(v) for v in value]
    return value


def _acyclic(steps: List[Dict[str, Any]]) -> None:
    deps = {s["id"]: s["dependencies"] for s in steps}
    state: Dict[str, int] = {}

    def visit(node: str, path: List[str]) -> None:
        if state.get(node) == 2:
            return
        if state.get(node) == 1:
            raise ValueError("steps depend on each other in a cycle: " + " -> ".join(path + [node]))
        state[node] = 1
        for dep in deps[node]:
            visit(dep, path + [node])
        state[node] = 2

    for step_id in deps:
        visit(step_id, [])


def _safe(text: str) -> str:
    return re.sub(r"[^A-Za-z0-9._-]", "_", text)


def main(argv: Optional[List[str]] = None) -> int:
    """``python -m loom_worker.definitions MODULE DIR``: write every Workflow the
    module defines at top level to DIR."""
    import importlib
    args = sys.argv[1:] if argv is None else argv
    if len(args) != 2:
        sys.stderr.write("usage: python -m loom_worker.definitions MODULE DIR\n")
        return 2
    module = importlib.import_module(args[0])
    workflows = [v for v in vars(module).values() if isinstance(v, Workflow)]
    if not workflows:
        sys.stderr.write(f"{args[0]} defines no Workflow\n")
        return 1
    for path in export(workflows, args[1]):
        print(path)
    return 0


if __name__ == "__main__":
    sys.exit(main())
