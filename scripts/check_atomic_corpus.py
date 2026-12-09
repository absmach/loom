#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Validate complete, sanitized S7 replay inputs without executing their contents.

Intake validation is not a parity run. CLI stream fragments and synthetic cases
cannot close the real-history gate. All artifact hashes cover sanitized bytes.
"""
import argparse
import hashlib
import json
from pathlib import Path, PurePosixPath
import stat

REQUIRED = {"input", "workspace_before", "workspace_after", "model_tool_history",
            "verification", "legacy_observation", "provider_usage"}
SCENARIOS = {"verified_generation", "repair_success", "repair_exhaustion",
             "resumed_conversation", "preview_cache", "publication_success", "publication_rejected", "no_changes", "rollback_success", "restore_success", "cancelled"}
MAX_TOTAL = 256 * 1024 * 1024
MAX_ARTIFACT = 64 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise ValueError(message)


def artifact(root, reference):
    require(isinstance(reference, dict), "artifact reference must be an object")
    name = reference.get("path")
    require(isinstance(name, str) and bool(name), "artifact path is required")
    path = PurePosixPath(name)
    require(not path.is_absolute() and ".." not in path.parts and "\\" not in name
            and str(path) == name, "artifact path must be canonical and relative")
    current = root
    for part in path.parts:
        current = current / part
        require(not current.is_symlink(), "artifact symlinks are forbidden")
    info = current.stat()
    require(stat.S_ISREG(info.st_mode), "artifact must be a regular file")
    require(type(reference.get("size_bytes")) is int and
            0 < info.st_size == reference["size_bytes"] <= MAX_ARTIFACT, "artifact size mismatch or limit")
    checksum = hashlib.sha256(current.read_bytes()).hexdigest()
    require(checksum == reference.get("sha256"), "artifact digest mismatch")
    return info.st_size


def validate(manifest):
    manifest = Path(manifest)
    require(not manifest.is_symlink(), "manifest symlinks are forbidden")
    root = manifest.parent.resolve()
    require(manifest.stat().st_size <= 1024 * 1024, "manifest exceeds limit")
    data = json.loads(manifest.read_text())
    require(isinstance(data, dict) and data.get("schema_version") == 1, "unsupported corpus schema")
    cases = data.get("cases")
    require(isinstance(cases, list) and 0 < len(cases) <= 100, "corpus must contain 1..100 cases")
    ids, scenarios, summaries = set(), set(), []
    total = 0
    for case in cases:
        require(isinstance(case, dict), "case must be an object")
        case_id = case.get("id")
        require(isinstance(case_id, str) and 0 < len(case_id) <= 128 and case_id not in ids,
                "case identity missing or duplicated")
        ids.add(case_id)
        provenance = case.get("provenance", {})
        require(isinstance(provenance, dict) and provenance.get("kind") in {"recorded_legacy", "synthetic"},
                "case provenance must identify recorded legacy or synthetic inputs")
        for key in ("source_revision", "capture_ref", "sanitization_review_ref"):
            require(isinstance(provenance.get(key), str) and bool(provenance[key]), "missing provenance " + key)
        tags = case.get("scenarios")
        require(isinstance(tags, list) and tags and all(isinstance(tag, str) and tag in SCENARIOS for tag in tags),
                "missing or unsupported scenario")
        references = case.get("artifacts")
        require(isinstance(references, dict) and REQUIRED <= references.keys(), "incomplete case artifacts")
        if "resumed_conversation" in tags:
            require("conversation_before" in references and "conversation_after" in references,
                    "resumed case needs both conversation checkpoints")
        for reference in references.values():
            total += artifact(root, reference)
            require(total <= MAX_TOTAL, "corpus exceeds total byte limit")
        if provenance["kind"] == "recorded_legacy":
            scenarios.update(tags)
        summaries.append({"id": case_id, "provenance": provenance, "scenarios": tags,
                          "artifact_count": len(references)})
    return {"result": "validated", "manifest_sha256": hashlib.sha256(manifest.read_bytes()).hexdigest(),
            "cases": summaries, "bytes_verified": total,
            "missing_recorded_scenarios": sorted(SCENARIOS - scenarios),
            "parity_execution": "not_run", "production_cutover": False}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("manifest", type=Path)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    try:
        report = validate(args.manifest)
        status = 0
    except (ValueError, OSError, TypeError) as error:
        report, status = {"result": "invalid", "error": str(error), "parity_execution": "not_run"}, 1
    with args.output.open("x") as output:
        json.dump(report, output, indent=2)
        output.write("\n")
    print(report["result"].upper(), args.output)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
