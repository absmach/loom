#!/usr/bin/env python3
"""Assemble S7c readiness evidence. Synthetic checks never authorize cutover.

This is an evidence index, not an operator authorization or real-history replay.
--require-cutover-ready fails while any migration gate remains open.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re


def summarize(integration, release):
    issues = []
    for label, report, required in (
        ("integration", integration, {"atomic-fresh-migrate", "atomic-contracts", "atomic-precommit", "atomic-boundaries",
                                     "cohort-seed", "cohort-rollback", "cohort-verify", "accounting-verify-fresh-vm"}),
        ("release", release, {"build", "nonroot-writable-state", "fresh-migrations", "release-controls"}),
    ):
        steps = {s["name"] for s in report.get("steps", []) if s.get("passed") is True}
        if report.get("result") != "passed" or report.get("cleanup") != "passed" or not required <= steps:
            issues.append(label + " qualification incomplete")
    source = integration.get("atomic_source_sha256", "")
    if not re.fullmatch(r"[0-9a-f]{64}", source) or source != release.get("atomic_source_sha256"):
        issues.append("integration and image were not qualified on the same Atomic source")
    pins = integration.get("dependency_pins", {})
    if set(pins) != {"loom_client", "loom_airlock", "airlock"} or any(
            not re.fullmatch(r"[0-9a-f]{40}", str(value)) for value in pins.values()) or pins != release.get("dependency_pins"):
        issues.append("dependency revisions missing or different")
    if integration.get("atomic_client") != "pinned":
        issues.append("integration did not exercise the release's pinned dependencies")
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", release.get("image_id", "")):
        issues.append("release image identity missing")
    gates = {
        "real_history_parity": "Complete sanitized recorded legacy histories and comparable replay results are still required.",
        "real_provider_cleanup": "Run the retained Kubernetes cleanup probe in the intended provider environment.",
        "real_provider_cost": "Compare retained gateway facts with actual provider usage and cost receipts.",
        "legacy_callers": "Previously accepted Atomic jobs and the synchronous restore compatibility API still require proven legacy drain before retirement.",
        "production_drain": "No live cohort cutover or production drain has been performed."
    }
    return {"schema_version": 1, "status": "blocked", "readiness_qualified": not issues,
            "production_cutover": False, "legacy_retirement_ready": False,
            "qualification_issues": issues, "blockers": gates,
            "atomic_source_sha256": source, "dependency_pins": pins,
            "image_id": release.get("image_id"),
            "atomic_base_revision": integration.get("atomic_base_revision"),
            "loom_base_revision": integration.get("loom_base_revision"),
            "loom_source_sha256": integration.get("loom_source_sha256"),
            "evidence_scope": "Isolated fixtures, fresh VM drills and local release packaging; no paid provider calls."}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--integration", type=Path, required=True)
    parser.add_argument("--release", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--require-cutover-ready", action="store_true")
    args = parser.parse_args()
    report = summarize(json.loads(args.integration.read_text()), json.loads(args.release.read_text()))
    report["evidence"] = {label: {"file": path.name, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
                          for label, path in (("integration", args.integration), ("release", args.release))}
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    print("BLOCKED: " + str(args.output))
    return 1 if args.require_cutover_ready or not report["readiness_qualified"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
