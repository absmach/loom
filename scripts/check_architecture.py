#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Enforce a generic Erlang engine and an Elixir product consuming only the SDK."""
from pathlib import Path
import re
ROOT = Path(__file__).resolve().parents[1]
product = ROOT / "packages/loom_code"
engine_roots = [ROOT / "apps/loom_core", ROOT / "apps/loom_store"]
engine = [p for root in engine_roots for p in (root / "src").glob("*.erl")]
assert not list((product / "src").glob("*.erl")), "Loom Code must not retain an Erlang compatibility application"
assert not list((product / "include").glob("*.hrl")), "Loom Code must not duplicate workflow records"
for root in engine_roots:
    for directory in [root / "src", root / "include"]:
        for path in directory.glob("*"):
            text = path.read_text()
            assert not re.search(r"\bloom_code\w*\b|Elixir\.Loom\.Code", text), f"Engine depends on product: {path}"
            assert not re.search(r"\bloom_(?:repo|merge|planner|review|repair|adapter_codex)\w*\s*:", text), f"Coding policy in engine: {path}"
modules = list((product / "lib").rglob("*.ex"))
assert modules, "Missing Elixir product"
for path in modules:
    text = path.read_text()
    assert not re.search(r":loom_\w+\s*\.", text), f"Product bypasses public SDK: {path}"
    assert not re.search(r":(?:mnesia|ets|dets)\s*\.", text), f"Product has private workflow persistence: {path}"
    assert not re.search(r"use\s+(?:GenServer|Supervisor)|@behaviour\s+:gen_statem", text), f"Product duplicates engine lifecycle: {path}"
for name in ["loom_elixir", "loom_dashboard"]:
    path = ROOT / "packages" / name / "mix.exs"
    assert "loom_code" not in path.read_text(), f"Product dependency in {path}"
assert '"packages/loom_code"' not in (ROOT / "rebar.config").read_text()
print(f"Architecture boundary passed: {len(engine)} Erlang engine modules; {len(modules)} Elixir product modules, public SDK only")

for root in [*(r / 'src' for r in engine_roots), ROOT/'packages/loom_elixir/lib',
             ROOT/'examples/dashboard_host/lib', ROOT/'examples/embedded_host/lib']:
    for path in root.rglob('*'):
        if path.suffix in ('.erl', '.ex'):
            assert not re.search(r'\bmnesia\s*[:.]|\bloom_(?:store|effects|outbox)_mnesia\b', path.read_text()), path
for path in [ROOT/'apps/loom_store/mix.exs', ROOT/'apps/loom_store/src/loom_store.app.src',
             ROOT/'packages/loom_code/mix.exs', ROOT/'examples/dashboard_host/mix.exs', ROOT/'examples/embedded_host/mix.exs']:
    assert 'mnesia' not in path.read_text().lower(), path
print('PostgreSQL-only durable runtime and release declarations passed')

# Service adapters consume public contracts; application clients do not embed an engine.
for path in (ROOT / 'packages/loom_server/lib').rglob('*.ex'):
    assert not re.search(r':loom_\w+\s*\.', path.read_text()), f'Server bypasses SDK: {path}'
client = ROOT / 'packages/loom_client'
assert not re.search(r'loom_(?:core|store|elixir|server)', (client / 'mix.exs').read_text())
for path in (client / 'lib').rglob('*.ex'):
    assert not re.search(r':loom_(?!trace\b)\w+\s*\.', path.read_text()), f'Client bypasses HTTP: {path}'
assert not re.search(r'loom_(?:core|store|elixir|server)', (ROOT/'apps/loom_trace/mix.exs').read_text())
print('Service SDK boundary and engine-independent client passed')

# Airlock workers must remain usable without embedding the Loom engine.
for path in (ROOT / 'packages/loom_airlock/lib').rglob('*.ex'):
    assert not re.search(r':loom_(?!trace\b)\w+\s*\.', path.read_text()), f'Airlock adapter bypasses HTTP: {path}'
    assert not re.search(r'\bLoom\.(?:Postgres|Workflow|Pools|Workers)\b', path.read_text()), f'Airlock adapter imports embedded SDK: {path}'
print('Airlock adapter consumes independent client contracts')

# Development tools exercise public contracts; fixture workers stay engine-independent.
for path in (ROOT / 'packages/loom_authoring/lib').rglob('*.ex'):
    assert not re.search(r':loom_\w+\s*\.', path.read_text()), f'Authoring tool bypasses SDK: {path}'
for package in ['examples/authoring_worker', 'examples/sample_worker']:
    assert not re.search(r'loom_(?:core|store|elixir|server)', (ROOT/package/'mix.exs').read_text())
    for directory in ['lib', 'priv']:
        for path in (ROOT/package/directory).rglob('*.ex'):
            assert not re.search(r':loom_\w+\s*\.', path.read_text()), f'Example worker bypasses HTTP: {path}'
print('Authoring tools use public SDK/client; example workers remain independent')
