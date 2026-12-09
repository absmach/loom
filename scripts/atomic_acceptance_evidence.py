# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Validate a reviewed activation package. Review authenticity is operator-attested.

No network calls, arbitrary commands, or provider side effects. All paths are
relative, size-bounded, hash-checked artifacts, using the corpus intake contract.
"""
from datetime import datetime, timezone, timedelta
from decimal import Decimal, InvalidOperation
from pathlib import Path
import re
from uuid import UUID

from atomic_parity import read_json, load, compare
from check_atomic_corpus import artifact, require, MAX_TOTAL

GATES = {"real_history_parity", "real_provider_cleanup", "real_provider_cost"}
CLEANUP_SCENARIOS = {"paused_writer", "interrupted_provisioning", "lost_stop_reply",
                     "restart_receipt", "repeat_creation_refused", "missing_is_unknown"}
COST_SCENARIOS = {"late_receipt", "restart", "duplicate_receipt", "no_start_zero"}


def text(value):
    return isinstance(value, str) and 0 < len(value) <= 1024 and bool(value.strip())


def sha(value):
    return isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None


def timestamp(value):
    require(isinstance(value, str), "UTC timestamp required")
    date = datetime.fromisoformat(value.replace("Z", "+00:00"))
    require(date.utcoffset() == timedelta(0), "timestamp must be UTC")
    return date


def identity_valid(identity):
    require(isinstance(identity, dict) and set(identity) == {
        "atomic_source_sha256", "loom_source_sha256", "dependency_pins", "image_id",
        "deployment_id", "runtime"}, "incomplete deployment identity")
    require(sha(identity["atomic_source_sha256"]) and sha(identity["loom_source_sha256"]),
            "source digests required")
    require(text(identity["deployment_id"]), "deployment identity required")
    require(isinstance(identity["image_id"], str) and
            re.fullmatch(r"sha256:[0-9a-f]{64}", identity["image_id"]), "immutable image required")
    pins = identity["dependency_pins"]
    require(isinstance(pins, dict) and set(pins) == {"loom_client", "loom_airlock", "airlock"} and
            all(isinstance(p, str) and re.fullmatch(r"[0-9a-f]{40}", p) for p in pins.values()),
            "exact dependency revisions required")
    runtime = identity["runtime"]
    require(isinstance(runtime, dict) and set(runtime) == {
        "provider", "cluster", "namespace", "runtime_class", "image_id"} and
        all(text(v) for v in runtime.values()) and
        re.fullmatch(r"sha256:[0-9a-f]{64}", runtime["image_id"]), "runtime identity required")


class Package:
    def __init__(self, path):
        self.path = Path(path)
        require(not self.path.is_symlink() and self.path.stat().st_size <= 1024 * 1024,
                "invalid package manifest")
        self.root = self.path.parent.resolve()
        self.total = 0

    def file(self, ref):
        self.total += artifact(self.root, ref)
        require(self.total <= MAX_TOTAL, "package exceeds total byte limit")
        return self.root / ref["path"]

    def json(self, ref):
        return read_json(self.file(ref))


def validate_package(path, base, now=None):
    now = now or datetime.now(timezone.utc)
    package = Package(path)
    data = read_json(package.path)
    require(type(data.get("schema_version")) is int and data["schema_version"] == 1,
            "unsupported activation package")
    identity = data.get("identity")
    identity_valid(identity)
    for field in ("atomic_source_sha256", "loom_source_sha256", "dependency_pins", "image_id"):
        require(identity[field] == base.get(field), "package differs from qualified " + field)
    accounts = data.get("accounts")
    require(isinstance(accounts, list) and 1 <= len(accounts) <= 1000 and
            all(isinstance(a, str) and str(UUID(a)) == a for a in accounts) and
            len(accounts) == len(set(accounts)), "canonical unique cohort accounts required")
    require(text(data.get("profile")) and data.get("workflow_version") == "2", "version-two profile required")
    require(type(data.get("max_jobs")) is int and 1 <= data["max_jobs"] <= 10000,
            "admission budget must be 1..10000")
    require(now < timestamp(data.get("expires_at")) <= now + timedelta(days=7),
            "acceptance must expire within seven days")
    gates = data.get("gates")
    require(isinstance(gates, dict) and set(gates) == GATES, "all three external activation gates required")
    accepted = {}
    for name, entry in gates.items():
        report = package.json(entry["report"])
        review = package.json(entry["review"])
        require(type(review.get("schema_version")) is int and review["schema_version"] == 1 and
                review.get("decision") == "accepted" and
                review.get("gate") == name and review.get("report_sha256") == entry["report"]["sha256"] and
                review.get("identity") == identity and text(review.get("reviewer")) and
                text(review.get("provenance_ref")), "missing hash-bound provenance review for " + name)
        require(now - timedelta(days=7) <= timestamp(review.get("reviewed_at")) <= now,
                "stale or future review for " + name)
        require(report.get("result") == "passed", "failed external report: " + name)
        if name == "real_history_parity":
            validate_parity(package, entry, report, identity)
        else:
            require(report.get("identity") == identity, "provider evidence deployment mismatch")
            require(now - timedelta(days=7) <= timestamp(report.get("observed_at")) <=
                    timestamp(review["reviewed_at"]), "stale, future or unreviewed provider evidence")
            if name == "real_provider_cleanup":
                validate_cleanup(package, report)
            else:
                validate_cost(package, report)
        accepted[name] = {"report_sha256": entry["report"]["sha256"],
                          "review_sha256": entry["review"]["sha256"]}
    return {key: data[key] for key in ("identity", "accounts", "profile", "workflow_version",
                                     "max_jobs", "expires_at")} | {"gates": accepted}


def validate_parity(package, entry, report, identity):
    manifest = package.file(entry["corpus"])
    intake, cases = load(manifest)
    package.total += intake["bytes_verified"]
    require(package.total <= MAX_TOTAL, "package exceeds total byte limit")
    require(not intake["missing_recorded_scenarios"] and
            all(c["provenance"]["kind"] == "recorded_legacy" for c in cases),
            "complete recorded histories required; synthetic cases cannot qualify")
    require(report.get("corpus_sha256") == intake["manifest_sha256"], "parity corpus mismatch")
    require(report.get("observations_sha256") == entry["observations"]["sha256"], "parity observations mismatch")
    compared = compare(cases, package.json(entry["observations"]))
    require(all(c["result"] == "matched" for c in compared) and report.get("cases") == compared,
            "recorded parity mismatch")
    execution = report.get("execution", {})
    require(execution.get("result") == "passed" and execution.get("cleanup") == "passed" and
            execution.get("atomic_client") == "pinned", "unqualified parity execution")
    for field in ("atomic_source_sha256", "loom_source_sha256", "dependency_pins"):
        require(execution.get(field) == identity[field], "parity deployment mismatch: " + field)


def validate_cleanup(package, report):
    require(report.get("provenance") == "provider_observation" and report.get("fresh_vm_receipt") is True,
            "real provider cleanup and fresh VM observation required")
    scenarios = report.get("scenarios")
    require(isinstance(scenarios, dict) and set(scenarios) == CLEANUP_SCENARIOS,
            "incomplete cleanup ambiguity scenarios")
    for name, case in scenarios.items():
        require(case.get("result") == "passed" and text(case.get("session_id")), "cleanup scenario failed: " + name)
        receipt = package.json(case["evidence"])
        require(receipt.get("session_id") == case["session_id"] and
                receipt.get("runtime") == report["identity"]["runtime"], "cleanup receipt identity mismatch")
        if name == "missing_is_unknown":
            require(receipt.get("state") == "unknown", "absence cannot establish termination")
        elif name == "repeat_creation_refused":
            require(receipt.get("state") == "creation_refused", "creation exclusion missing")
        else:
            require(receipt.get("state") == "stopped" and text(receipt.get("provider_receipt")) and
                    receipt.get("creation_fenced") is True, "authoritative stopped receipt required")


def amount(value):
    require(isinstance(value, str) and len(value) <= 128 and re.fullmatch(r"\d+(\.\d+)?", value),
            "bounded nonnegative decimal string required")
    try:
        return Decimal(value)
    except InvalidOperation as exc:
        raise ValueError("invalid amount") from exc


def validate_cost(package, report):
    require(report.get("provenance") == "provider_receipts" and report.get("fresh_vm_settlement") is True and
            type(report.get("held_reservations")) is int and report["held_reservations"] == 0 and
            report.get("pricing_caught_up") is True,
            "provider settlement after restart required")
    calls = report.get("calls")
    require(isinstance(calls, list) and 0 < len(calls) <= 10000, "provider calls required")
    ids, scenarios = set(), set()
    paid = False
    for call in calls:
        require(text(call.get("call_id")) and call["call_id"] not in ids, "duplicate accounting call")
        ids.add(call["call_id"])
        tags = call.get("scenarios")
        require(isinstance(tags, list) and all(t in COST_SCENARIOS for t in tags), "invalid accounting scenarios")
        scenarios.update(tags)
        receipt = package.json(call["receipt"])
        require(receipt.get("call_id") == call["call_id"] and
                receipt.get("runtime") == report["identity"]["runtime"], "provider receipt identity mismatch")
        require(text(call.get("pricing_revision")) and text(call.get("currency")) and
                receipt.get("currency") == call["currency"] and call.get("credits_released") is True and
                type(call.get("settlement_count")) is int and call["settlement_count"] == 1,
                "unsettled, unpriced or duplicate usage")
        usage = call.get("gateway_usage")
        require(isinstance(usage, dict) and bool(usage) and
                all(type(v) is int and v >= 0 for v in usage.values()) and
                receipt.get("usage") == usage, "gateway/provider usage mismatch")
        cost = amount(call.get("gateway_cost"))
        require(cost == amount(receipt.get("cost")) and
                amount(call.get("billed_credits")) == amount(call.get("expected_credits")),
                "provider cost or rated credit mismatch")
        if "no_start_zero" in tags:
            require(cost == 0 and all(v == 0 for v in usage.values()) and
                    amount(call["billed_credits"]) == 0 and receipt.get("provenance") == "durable_no_start",
                    "no-start must settle zero against durable evidence")
        else:
            require(receipt.get("provenance") == "actual_provider" and text(receipt.get("provider_receipt")),
                    "actual provider usage receipt required")
            paid |= cost > 0
    require(paid and scenarios >= COST_SCENARIOS, "real paid usage and all settlement scenarios required")
