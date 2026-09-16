#!/usr/bin/env python3
"""Enforce the generic engine/product boundary without compiling coding packages."""
from pathlib import Path
import re
ROOT = Path(__file__).resolve().parents[1]
product = ROOT / "packages/loom_code/src"
engine_roots = [ROOT / "apps/loom_core", ROOT / "apps/loom_store"]
product_modules = {p.stem for p in product.glob("*.erl")}
engine_modules = {p.stem for root in engine_roots for p in (root / "src").glob("*.erl")}
assert not (product_modules & engine_modules), "Product and engine module names overlap"
for root in engine_roots:
    for directory in [root / "src", root / "include"]:
        for path in directory.glob("*"):
            if path.suffix not in [".erl", ".hrl", ".src"]:
                continue
            references = set(re.findall(r"\bloom_[a-z0-9_]+\b", path.read_text()))
            assert not (references & product_modules), f"Engine refers to coding implementation: {path}: {references & product_modules}"
# The compatibility runner may reuse generic process primitives, never native
# workflow internals or private workflow/store records.
primitives = {"loom_worker", "loom_worker_sup", "loom_job", "loom_job_sup", "loom_notification_adapter"}
for path in product.glob("*.erl"):
    references = set(re.findall(r"\b(loom_[a-z0-9_]+)\s*:", path.read_text()))
    assert not ((references & engine_modules) - primitives), f"Coding runner depends on engine internals: {path}: {(references & engine_modules) - primitives}"
for root in [ROOT / "packages/loom_elixir", ROOT / "packages/loom_dashboard"]:
    assert "loom_code" not in (root / "mix.exs").read_text(), f"Product dependency in {root}"
print(f"Architecture boundary passed: {len(engine_modules)} generic modules; {len(product_modules)} coding modules")
