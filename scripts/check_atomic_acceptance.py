#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Validate readiness and optional reviewed activation evidence; never activate a cohort."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from atomic_acceptance_evidence import validate_package
from atomic_parity import read_json


def summarize(integration, release, package=None, now=None):
    issues = []
    for label, report, required in (
        ("integration", integration, {"atomic-fresh-migrate", "atomic-contracts", "atomic-precommit", "atomic-boundaries",
                                     "cohort-seed", "cohort-rollback", "cohort-verify", "accounting-verify-fresh-vm",
                                     "acceptance-seed", "acceptance-race", "acceptance-revoke", "acceptance-verify"}),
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
        "legacy_callers": "Atomic-owned jobs still require proven legacy drain before retiring their dispatcher, reconciler and lease execution paths.",
        "production_drain": "No live cohort cutover or production drain has been performed."
    }
    report = {"schema_version": 2, "status": "blocked", "readiness_qualified": not issues,
            "activation_ready": False,
            "production_cutover": False, "legacy_retirement_ready": False,
            "qualification_issues": issues, "blockers": gates,
            "atomic_source_sha256": source, "dependency_pins": pins,
            "image_id": release.get("image_id"),
            "atomic_base_revision": integration.get("atomic_base_revision"),
            "loom_base_revision": integration.get("loom_base_revision"),
            "loom_source_sha256": integration.get("loom_source_sha256"),
            "evidence_scope": "Isolated fixtures, fresh VM drills and local release packaging; no paid provider calls."}
    if package is not None:
        try:
            activation = validate_package(package, report, now)
            if not issues:
                report.update(activation=activation, activation_ready=True, status="activation_ready",
                              evidence_scope="Reviewed artifact package; provenance requires release-operator attestation.")
                for gate in activation["gates"]:
                    gates.pop(gate)
        except (ValueError, OSError, KeyError, TypeError, AttributeError, OverflowError) as error:
            issues.append("activation package: " + str(error))
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--integration", type=Path, required=True)
    parser.add_argument("--release", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--package", type=Path, help="Reviewed, hash-bound external evidence manifest")
    parser.add_argument("--require-cutover-ready", "--require-activation-ready", action="store_true")
    args = parser.parse_args()
    report = summarize(read_json(args.integration), read_json(args.release), args.package)
    report["evidence"] = {label: {"file": path.name, "sha256": hashlib.sha256(path.read_bytes()).hexdigest()}
                          for label, path in (("integration", args.integration), ("release", args.release))}
    if args.package and args.package.is_file():
        report["evidence"]["package"] = {"file": args.package.name,
                                        "sha256": hashlib.sha256(args.package.read_bytes()).hexdigest()}
    args.output.write_text(json.dumps(report, indent=2) + "\n")
    print(report["status"].upper() + ": " + str(args.output))
    return 1 if report["qualification_issues"] or (args.require_cutover_ready and not report["activation_ready"]) else 0


if __name__ == "__main__":
    raise SystemExit(main())
