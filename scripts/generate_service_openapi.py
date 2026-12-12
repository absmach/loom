#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Generate/check the reviewed HTTP v1 contract. No engine or network required."""
import argparse
import copy
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUTPUT = ROOT / "packages/loom_server/priv/openapi.json"
MAX = 9007199254740991
MAX_WAIT_MS = 31536000000  # a year: the longest run, wait or sleep


def integer(low=0, high=MAX):
    return {"type": "integer", "minimum": low, "maximum": high}


def string(size=256, minimum=0):
    # Native limits are UTF-8 byte limits, not Unicode character counts.
    return {"type": "string", "minLength": minimum, "maxLength": size,
            "x-max-utf8-bytes": size}


def enum(*values):
    return {"type": "string", "enum": list(values)}


def array(item, low, high):
    return {"type": "array", "items": item, "minItems": low, "maxItems": high}


def obj(fields, optional=()):
    return {"type": "object", "properties": fields,
            "required": [k for k in fields if k not in optional], "additionalProperties": False}


ID = string(256, 1)
BOOL = {"type": "boolean"}
JSON_VALUE = {"description": "Native bounded JSON; null is preserved. Input depth at most 24 before native validation."}
REV = {"command_id": ID, "expected_revision": integer()}
ATTEMPT = {**REV, "step_id": ID, "attempt_id": ID}
SESSION = obj({"namespace": ID, "id": ID})
METRIC_NAME = {**string(64, 1), "pattern": "^[a-z0-9._-]+$"}
METRIC = obj({"name": METRIC_NAME, "unit": METRIC_NAME})
MEASUREMENTS = obj({"status": enum("reported", "not_applicable", "unknown"),
                    "counters": array(obj({"name": METRIC_NAME, "unit": METRIC_NAME, "value": integer()}), 0, 16)})
ATTRIBUTION = obj({"status": enum("reported", "not_applicable", "unknown"),
                   "identities": array(obj({"kind": METRIC_NAME, "name": string(160), "source": string(160)}, ["source"]), 0, 8)})
for evidence_schema, collection in [(MEASUREMENTS, "counters"), (ATTRIBUTION, "identities")]:
    evidence_schema["allOf"] = [{"if": {"properties": {"status": {"const": "reported"}}},
                                 "then": {"properties": {collection: {"minItems": 1}}},
                                 "else": {"properties": {collection: {"maxItems": 0}}}}]
SUBMIT = obj({"command_id": ID, "workflow": ID, "version": ID, "host_run_id": ID,
              "input": JSON_VALUE, "session": SESSION, "expected_definition_digest": string(64, 64),
              "priority": enum("low", "normal", "high", "critical"),
              "tags": array(string(64), 1, 16), "ttl_ms": integer(1000, 2592000000),
              "idempotency_window_ms": integer(1000, 31536000000),
              "start_at_unix_ms": integer(), "delay_ms": integer(1, 31536000000),
              # Where the run pauses by itself (set_breakpoints replaces them later).
              "breakpoints": array(obj({"step_id": ID, "key_prefix": string(256)}, ["key_prefix"]), 0, 16)},
             ["session", "expected_definition_digest", "priority", "tags", "ttl_ms", "idempotency_window_ms",
              "start_at_unix_ms", "delay_ms", "breakpoints"])
STATUS = enum("running", "waiting_for_approval", "paused", "cancelling", "completed", "failed", "rejected", "cancelled", "suspended", "held")
PAGE = {"limit": integer(1, 100), "cursor": string(1024)}
# A path and one operator, or an any_of / all_of group (components/schemas/Condition).
CONDITION = {"$ref": "#/components/schemas/Condition"}
LIST = {**PAGE, "where": array(CONDITION, 1, 8), "name": ID, "tag": string(64), "worker_build": ID, "after_id": string(), "order": enum("workflow_id", "created_desc"), "totals": BOOL,
        "search": string(), "status": STATUS, "created_from_unix_ms": integer(),
        "created_before_unix_ms": integer(), "scan_limit": integer(1, 200000),
        "include_execution": BOOL, "execution_scan_limit": integer(1, 200000),
        "include_usage": BOOL, "include_contributors": BOOL, "contributor_cursor": string(1024),
        "contributor_limit": integer(1, 100), "attempt_scan_limit": integer(1, 200000)}
EVIDENCE = {"after_sequence": integer(), "limit": integer(1, 64)}
DISCOVERY = {**PAGE, "search": string(), "type": string(), "scan_limit": integer(1, 10000), "event_scan_limit": integer(1, 10000)}
RESPONSES = {
    "Projection": {"type": "object", "additionalProperties": True,
                   "description": "Native authorized projection. Preserve unknown/coverage/freshness and additional fields. See API.md for each projection."},
    "Error": {"type": "object", "required": ["schema_version", "error"], "properties": {
        "schema_version": {"const": 1}, "error": {"type": "object", "required": ["code"],
            "properties": {"code": {"type": "string"}, "path": {"type": "array", "items": {}},
                           "reason": {"type": "string"}, "oldest_cursor": integer(), "latest_cursor": integer()}, "additionalProperties": True}}},
}


def components_refs(value):
    """Point the authoring schema's $defs references at OpenAPI components."""
    if isinstance(value, dict):
        return {k: ("#/components/schemas/" + {"definition": "WorkflowDefinition", "condition": "Condition"}[v.split("/")[-1]]
                    if k == "$ref" and v.startswith("#/$defs/") else components_refs(v)) for k, v in value.items()}
    if isinstance(value, list):
        return [components_refs(v) for v in value]
    return value


AUTHORING_SCHEMA = json.loads((ROOT / "packages/loom_authoring/priv/definition.schema.json").read_text())
AUTHORING_DEFINITION = components_refs({k: v for k, v in AUTHORING_SCHEMA.items() if k not in ("$defs", "$id", "$schema")})
RESPONSES.update({
    "WorkflowDefinition": components_refs(AUTHORING_SCHEMA["$defs"]["definition"]),
    "Condition": components_refs(AUTHORING_SCHEMA["$defs"]["condition"]),
    "AuthoringSchema": obj({"schema_version": {"const": 1}, "capabilities": {"type": "object"}, "definition": {"type": "object"}}),
    "AuthoringCatalogue": obj({"schema_version": {"const": 1}, "profile": {"const": "workflow-v1"},
        "entries": array({"oneOf": [
            obj({"kind": {"const": "operation"}, "operation": ID, "version": ID,
                 "effect": enum("read_only", "billable", "idempotent_mutation", "uncertain_mutation"),
                 "dispatch": enum("execute", "submit", "remote"), "reserve_microunits": integer(),
                 "automatic_retry": BOOL, "contract": {"type": ["object", "null"]}}, ["automatic_retry"]),
            obj({"kind": {"const": "workflow"}, "name": ID, "version": ID, "definition_digest": string(64, 64)})]}, 0, 20),
        "has_more": BOOL, "next_cursor": {"type": ["string", "null"], "maxLength": 128}}),
    "AuthoringValidation": obj({"schema_version": {"const": 1}, "profile": {"const": "workflow-v1"},
        "valid": BOOL, "diagnostics": array(obj({"code": ID, "path": string(131072), "message": string(512)}), 0, 32),
        "truncated": BOOL, "checks": enum("structure", "structure_and_catalogue", "structure_and_visible_catalogue"),
        "definition_digest": string(64, 64), "summary": {"type": "object"}}, ["definition_digest", "summary"]),
})


def generate():
    paths = {}

    def add(name, method, path, fields=None, required=(), body=None, role=None, sse=False, schema="Projection"):
        parameters = [{"name": part[1:-1], "in": "path", "required": True, "schema": ID}
                      for part in path.split("/") if part.startswith("{")]
        for key, value in (fields or {}).items():
            param = {"name": key, "in": "query", "required": key in required}
            if value.get("type") in ["object", "array"]:
                param["content"] = {"application/json": {"schema": value}}
            else:
                param["schema"] = value
            parameters.append(param)
        if name == "events":
            parameters += [{"name": "Last-Event-ID", "in": "header", "schema": string(16),
                            "description": "Unsigned sequence; takes precedence over URL cursor."}]
        response = {"application/json": {"schema": {"$ref": "#/components/schemas/" + schema}}}
        if sse:
            response["text/event-stream"] = {"schema": {"type": "string",
                "description": "One bounded SSE page, then close. Events end in loom_page metadata; activity uses loom_activity_page. Reconnect from the acknowledged cursor."}}
        op = {"operationId": name, "summary": name.replace("_", " ").capitalize(),
              "parameters": parameters, "x-reject-unknown-query-fields": True,
              "x-service-role": role or "authenticated application/operator principal (worker-only credentials excluded)",
              "x-native-authorization": "Required in addition to service roles, including replay",
              "responses": {"200": {"description": "Success or recorded command receipt; acceptance is not completion.", "content": response}}}
        for status in [401, 403, 404, 409, 413, 415, 422, 429, 503]:
            op["responses"][str(status)] = {"description": "See HTTP v1 error contract.", "content": {"application/json": {"schema": {"$ref": "#/components/schemas/Error"}}}}
        if body:
            op["requestBody"] = {"required": True, "content": {"application/json": {"schema": body}}, "x-max-bytes": 131072}
        paths.setdefault(path, {})[method] = op

    run = "/v1/runs/{run}"
    attempt = run + "/steps/{step}/attempts/{attempt}"
    add("capabilities", "get", "/v1/capabilities")
    add("authoring_schema", "get", "/v1/authoring/schema", schema="AuthoringSchema")
    add("authoring_catalogue", "get", "/v1/authoring/catalogue", {"limit": integer(1, 20), "cursor": string(128)}, schema="AuthoringCatalogue")
    add("validate_definition", "post", "/v1/authoring/validate", body=obj({"definition": AUTHORING_DEFINITION}), schema="AuthoringValidation")
    add("submit", "post", "/v1/runs", body=SUBMIT)
    add("submit_many", "post", "/v1/runs/bulk", body=obj({"runs": array(SUBMIT, 1, 100)}))
    # Message the key's active run or start it: a submission without command_id.
    with_start = copy.deepcopy(SUBMIT)
    del with_start["properties"]["command_id"]
    with_start["required"] = [k for k in with_start["required"] if k != "command_id"] + ["key", "message_id", "value"]
    with_start["properties"].update({"key": ID, "message_id": ID, "value": JSON_VALUE})
    add("message_with_start", "post", "/v1/runs/message-with-start", body=with_start)
    add("get", "get", run)
    # A run read token for browsers (server read_tokens secret).
    add("create_read_token", "post", run + "/read-tokens", body=obj({"ttl_seconds": integer(60, 86400)}, ["ttl_seconds"]))
    add("replay", "post", run + "/replay",
        body=obj({"command_id": ID, "input": JSON_VALUE, "host_run_id": ID}, ["input", "host_run_id"]))
    add("rewind", "post", run + "/rewind",
        body=obj({"command_id": ID, "step_id": ID, "host_run_id": ID, "journal": enum("reuse", "fresh"),
                  "step_inputs": array(obj({"step_id": ID, "input": JSON_VALUE}), 1, 32),
                  "allow_active": BOOL},
                 ["host_run_id", "journal", "step_inputs", "allow_active"]))
    add("fork", "post", run + "/fork",
        body=obj({"command_id": ID, "step_id": ID, "host_run_id": ID, "journal": enum("reuse", "fresh"),
                  "step_inputs": array(obj({"step_id": ID, "input": JSON_VALUE}), 1, 32)},
                 ["host_run_id", "journal", "step_inputs"]))
    add("list", "get", "/v1/runs", LIST)
    add("events", "get", run + "/events", {"after_sequence": integer(), "limit": integer(1, 100), "types": array(ID, 1, 16)}, sse=True)
    add("attempts", "get", run + "/attempts", {**PAGE, "include_waits": BOOL, "attempt_scan_limit": integer(1, 10000)})
    add("journal", "get", run + "/steps/{step}/journal")
    # Replay checking: the recorded envelope, then one journal request of the code
    # being checked (a worker journal_begin without identity) after `requested`.
    add("replay_step", "get", run + "/steps/{step}/replay")
    add("replay_check", "post", run + "/steps/{step}/replay-check", body=obj({
        "requested": array(ID, 0, 512), "request": {"type": "object"}, "done": {"const": True}},
        optional=("request", "done")))
    add("stream", "get", run + "/stream", {"after": integer(0), "limit": integer(1, 500), "wait_ms": integer(0, 25000)})
    add("attempt", "get", attempt)
    for name in ["activity", "spans", "child_runs"]:
        add(name, "get", attempt + "/" + name.replace("_", "-"), EVIDENCE, sse=name == "activity")
    child = copy.deepcopy(SUBMIT)
    child["properties"]["span_id"] = ID
    add("submit_child", "post", attempt + "/child-runs", body=child)
    add("cancel", "post", run + "/cancel", body=obj({**REV, "reason": string(4096)}))
    for name in ["pause", "unpause"]:
        add(name, "post", run + "/" + name, body=obj({**REV, "reason": string(4096)}, optional=("expected_revision",)))
    add("resolve_step", "post", run + "/resolve-step", body=obj({**REV, "step_id": ID,
        "outcome": enum("completed", "skipped"), "output": JSON_VALUE, "reason": string(4096)},
        optional=("expected_revision", "output")))
    # Where a run pauses by itself: before an operation step, or a journaled call by key prefix.
    # Scores of a run's result (loom_score), and their averages.
    add("score_run", "post", run + "/scores", body=obj({"score_id": ID, "name": ID,
        "value": {"type": "number", "minimum": -1e15, "maximum": 1e15}, "comment": string(1024)}, ["comment"]))
    add("score_summary", "get", "/v1/scores", {"workflow": ID, "worker_build": ID, "name": ID})
    add("set_breakpoints", "post", run + "/breakpoints", body=obj({**REV, "breakpoints": SUBMIT["properties"]["breakpoints"]},
        optional=("expected_revision",)))
    # Move a sleeping or waiting step's timer: exactly one of wake_at_unix_ms and delay_ms.
    add("reschedule_timer", "post", run + "/reschedule", body=obj({**REV, "step_id": ID,
        "wake_at_unix_ms": integer(), "delay_ms": integer(0, 31536000000), "reason": string(4096)},
        optional=("expected_revision", "wake_at_unix_ms", "delay_ms")))
    add("answer", "post", run + "/answers", body=obj({**REV, "step_id": ID, "key": ID,
        "answer": JSON_VALUE}, optional=("expected_revision", "key")))
    add("decide_gate", "post", run + "/gate-decisions", body=obj({**REV, "gate_id": ID,
        "candidate_digest": string(64, 64), "evidence_digest": string(64, 64), "policy_version": ID,
        "decision": enum("approve", "reject"), "receipt_ref": ID}))
    for name, fields in {"retry": ATTEMPT, "resume": REV, "reconcile": ATTEMPT, "cancel_effect": ATTEMPT,
                         "schedule_retry": {**ATTEMPT, "not_before_unix_ms": integer(1)},
                         "cancel_retry": {**REV, "schedule_command_id": ID}}.items():
        add(name, "post", run + "/" + name.replace("_", "-"), body=obj(fields))
    add("sessions", "get", "/v1/sessions", {**PAGE, "session": SESSION, "scan_limit": integer(1, 10000)})
    add("aggregate", "get", "/v1/run-aggregates", {k: v for k, v in LIST.items() if k not in ["limit", "cursor", "after_id", "order", "totals"]}, ["created_from_unix_ms", "created_before_unix_ms"])
    add("history", "get", "/v1/run-history", {"from_unix_ms": integer(), "before_unix_ms": integer(), "bucket_ms": integer(1), "search": string(), "status": STATUS, "scan_limit": integer(1, 200000)}, ["from_unix_ms", "before_unix_ms", "bucket_ms"])
    add("attention", "get", "/v1/attention", {**PAGE, "kind": enum("all", "approval_needed", "outcome_unknown", "recovery_required", "cleanup_unconfirmed", "capacity_blocked", "budget_blocked"), "scan_limit": integer(1, 10000), "attempt_scan_limit": integer(1, 10000)})
    for name, path in [("event_feed", "/v1/events"), ("scheduled_runs", "/v1/scheduled-runs")]:
        add(name, "get", path, DISCOVERY)
    for name in ["cancel", "retry"]:
        target = {"workflow_id": ID, "expected_revision": integer()}
        if name == "retry":
            target.update(step_id=ID, attempt_id=ID)
        add("bulk_" + name, "post", "/v1/bulk/" + name, body=obj({"command_id": ID, "reason": string(4096), "targets": array(obj(target), 1, 20)}))
    # Bulk action on the runs a search selects, and its preview.
    OPERATION = enum("cancel", "pause", "unpause", "resume", "retry", "rewind", "message")
    SELECTION = obj({k: LIST[k] for k in ["status", "name", "tag", "search", "where", "worker_build",
                                          "created_from_unix_ms", "created_before_unix_ms", "scan_limit"]},
                    ["status", "name", "tag", "search", "where", "worker_build",
                     "created_from_unix_ms", "created_before_unix_ms", "scan_limit"])
    add("bulk_select", "post", "/v1/bulk/select", body=obj({
        "command_id": ID, "reason": string(4096), "operation": OPERATION, "selection": SELECTION,
        "limit": integer(1, 1000), "step_id": ID, "journal": enum("reuse", "fresh"), "value": JSON_VALUE},
        ["limit", "step_id", "journal", "value"]))
    add("bulk_preview", "post", "/v1/bulk/preview", body=obj({
        "operation": OPERATION, "selection": SELECTION, "limit": integer(1, 1000)}, ["limit"]))
    add("bulk_result", "get", "/v1/bulk-commands/{command}")
    for name, path, key, value, role in [
        ("capacity", "capacity", "max_workers", integer(0, 1024), "operator"),
        ("outstanding_capacity", "outstanding-capacity", "max_outstanding", {**integer(0, 1000000), "type": ["integer", "null"]}, "operator"),
        ("budget", "budget", "budget_microunits", {**integer(), "type": ["integer", "null"]}, "accounting"),
        ("worker_build", "worker-build", "current", {**ID, "type": ["string", "null"]}, "operator")]:
        add(name, "get", "/v1/admin/" + path, role=role)
        extra, optional = {}, []
        if name == "worker_build":
            # Gradual rollout: a share of new pinned runs takes the ramp's build.
            extra = {"ramp": {"anyOf": [obj({"build": ID, "percent": integer(1, 99),
                                              "rollback": obj({"min_runs": integer(1, 10000),
                                                               "max_failure_percent": integer(1, 100),
                                                               # Roll back when the ramp's runs score low.
                                                               "score": obj({"name": ID, "min_scores": integer(1, 10000),
                                                                             "below": {"type": "number"}})},
                                                              ["min_runs", "max_failure_percent", "score"])},
                                             ["rollback"]), {"type": "null"}]}}
            optional = ["ramp"]
        add("set_" + name, "post", "/v1/admin/" + path,
            body=obj({**REV, key: value, "reason": string(4096), **extra}, optional), role=role)
        add(name + "_result", "get", "/v1/admin/" + path + "/commands/{command}", role=role)
    # Bad-deploy recovery: rewind runs a bad build ran onto the current build (a bulk command).
    add("recover_build", "post", "/v1/admin/worker-build/recover",
        body=obj({"command_id": ID, "bad_build": ID, "reason": string(4096),
                  "statuses": array(enum("failed", "completed", "cancelled", "rejected"), 1, 4),
                  "workflow_ids": array(ID, 1, 100), "journal": enum("reuse", "fresh"),
                  "limit": integer(1, 100)},
                 ["statuses", "workflow_ids", "journal", "limit"]), role="operator")
    add("definition_pause", "get", "/v1/definitions/{name}/pause", role="operator")
    add("set_definition_pause", "post", "/v1/definitions/{name}/pause",
        body=obj({**REV, "paused": BOOL, "reason": string(4096), "mode": enum("hold", "reject"),
                  "max_held": integer(1, 10000), "max_hold_ms": integer(1000, MAX_WAIT_MS),
                  "release_per_second": integer(1, 1000)},
                 ["mode", "max_held", "max_hold_ms", "release_per_second"]), role="operator")
    for name in ["executors", "resources", "telemetry"]:
        add(name, "get", "/v1/" + name, role="operator" if name == "telemetry" else None)
    # Shared rate limiters and their busiest buckets (native observe_rate_limits).
    add("rate_limits", "get", "/v1/rate-limits")
    add("set_rate_limit", "post", "/v1/rate-limits",
        body=obj({**REV, "limiter": string(128, 1), "reason": string(4096), "limit": integer(1, 1000000000),
                  "period_ms": integer(1000, 86400000), "partition": enum("instance", "tenant"),
                  "max_keys": integer(1, 4096), "remove": BOOL},
                 ["limit", "period_ms", "partition", "max_keys", "remove"]), role="operator")
    add("rate_limit_result", "get", "/v1/rate-limits/commands/{command}", role="operator")
    # Circuit breakers: state, and operator overrides (native observe/manage_circuit_breakers).
    add("circuit_breakers", "get", "/v1/circuit-breakers")
    add("set_circuit_breaker", "post", "/v1/circuit-breakers",
        body=obj({"command_id": ID, "circuit_breaker": string(128, 1), "state": enum("open", "closed", "auto"),
                  "reason": string(4096)}), role="operator")
    add("circuit_breaker_result", "get", "/v1/circuit-breakers/commands/{command}", role="operator")
    add("clear_step_cache", "post", "/v1/step-cache/clear", body=obj({"namespace": ID}))
    # Keyed durable state (agent memory): one key of a store in the caller's scope
    # (native read_memory / write_memory). expected_revision 0: the key must not exist.
    add("list_memory", "get", "/v1/memory/{store}", {"prefix": string(256), "after": string(256),
                                                       "limit": integer(1, 100)})
    add("get_memory", "get", "/v1/memory/{store}/{key}")
    add("put_memory", "post", "/v1/memory/{store}/{key}",
        body=obj({"value": JSON_VALUE, "expected_revision": integer(0), "ttl_ms": integer(1000, 315360000000)},
                 ["expected_revision", "ttl_ms"]))
    add("delete_memory", "post", "/v1/memory/{store}/{key}/delete",
        body=obj({"expected_revision": integer(0)}, ["expected_revision"]))
    add("measurements", "get", run + "/measurements", {"metrics": array(METRIC, 1, 16), "attempt_scan_limit": integer(1, 10000), "include_contributors": BOOL, "contributor_cursor": string(1024), "contributor_limit": integer(1, 100)}, ["metrics"])
    report = obj({**REV, "reason": string(512), "measurements": MEASUREMENTS, "attribution": ATTRIBUTION}, ["measurements", "attribution"])
    report["anyOf"] = [{"required": ["measurements"]}, {"required": ["attribution"]}]
    report["x-native-max-encoded-bytes"] = 8192
    add("report_attempt", "post", attempt + "/reports", body=report, role="reporter")
    add("correct_usage", "post", attempt + "/usage-corrections", body=obj({**REV, "reason": string(512), "expected_usage_microunits": integer(), "usage_microunits": integer(), "receipt_ref": ID}), role="accounting")
    schedule = obj({"command_id": ID, "schedule_id": ID, "workflow": ID, "version": ID, "input": JSON_VALUE,
                    "reason": string(4096), "start_at_unix_ms": integer(1), "timezone": {**string(128), "description": "IANA timezone for cron; UTC required for fixed intervals. DST gaps are skipped and folds run twice. Rules are pinned when created."},
                    "misfire": enum("skip", "coalesce"), "misfire_grace_ms": integer(0, 31535999999),
                    "enabled": BOOL, "interval_ms": integer(1000, 31536000000), "cron": string(), "once": {"const": True, "description": "Run once at start_at_unix_ms (UTC)."}, "overlap": enum("allow", "forbid", "buffer_one", "cancel_other")}, ["interval_ms", "cron", "once", "overlap"])
    schedule["oneOf"] = [{"required": ["interval_ms"], "properties": {"timezone": {"const": "UTC"}}, "not": {"anyOf": [{"required": ["cron"]}, {"required": ["once"]}]}},
                         {"required": ["cron"], "not": {"anyOf": [{"required": ["interval_ms"]}, {"required": ["once"]}]}},
                         {"required": ["once"], "properties": {"timezone": {"const": "UTC"}}, "not": {"anyOf": [{"required": ["interval_ms"]}, {"required": ["cron"]}]}}]
    add("create_schedule", "post", "/v1/schedules", body=schedule)
    # A key path and exactly one operator (loom_condition).
    bound = {"type": ["number", "string"]}
    operators = {"equals": JSON_VALUE, "not_equals": JSON_VALUE, "in": array(JSON_VALUE, 1, 32),
                 "not_in": array(JSON_VALUE, 1, 32), "gt": bound, "gte": bound, "lt": bound, "lte": bound,
                 "exists": BOOL, "contains": JSON_VALUE, "starts_with": string(1024)}
    event_filter = obj({"path": array(string(256), 0, 16), **operators}, list(operators))
    event_filter["oneOf"] = [{"required": [op]} for op in operators]
    add("create_event_trigger", "post", "/v1/event-triggers", body=obj({
        "command_id": ID, "trigger_id": ID, "event_type": ID, "workflow": ID, "version": ID, "input": JSON_VALUE,
        "enabled": BOOL, "reason": string(4096), "filter": array(event_filter, 0, 8),
        "batch": obj({"max_size": integer(1, 100), "timeout_ms": integer(1000, 3600000),
                      "key": array(string(256), 1, 16)}, ["key"])}, ["filter", "batch"]))
    add("event_triggers", "get", "/v1/event-triggers")
    add("event_trigger", "get", "/v1/event-triggers/{trigger}")
    add("set_event_trigger", "post", "/v1/event-triggers/{trigger}/set", body=obj({**REV, "enabled": BOOL, "reason": string(4096)}))
    add("publish_event", "post", "/v1/events", body=obj({"event_id": ID, "type": ID, "payload": JSON_VALUE}))
    add("send_request", "post", run + "/requests", body=obj({"request_id": ID, "step_id": ID, "name": ID,
        "value": JSON_VALUE, "timeout_ms": integer(1, 60000)}))
    add("schedules", "get", "/v1/schedules", {"after_id": string(), "limit": integer(1, 100)})
    add("schedule", "get", "/v1/schedules/{schedule}")
    add("set_schedule", "post", "/v1/schedules/{schedule}/set", body=obj({**REV, "enabled": BOOL, "reason": string(4096)}))
    add("trigger_schedule", "post", "/v1/schedules/{schedule}/trigger", body=obj({**REV, "reason": string(4096)}))
    add("backfill_schedule", "post", "/v1/schedules/{schedule}/backfill",
        body=obj({**REV, "start_at_unix_ms": integer(), "end_before_unix_ms": integer(1), "reason": string(4096)}))
    add("schedule_history", "get", "/v1/schedules/{schedule}/history", {"after_sequence": integer(), "limit": integer(1, 100)})
    add("schedule_result", "get", "/v1/schedule-commands/{command}")
    nullable_units = {"anyOf": [integer(), {"type": "null"}]}
    life_page = {"after_id": string(256), "limit": integer(1, 32)}
    life_fields = {
        "status": {}, "policy_get": {},
        "archive_gc_preview": {"after_id": string(256), "limit": integer(1, 32), "min_age_ms": integer(3600000, 315360000000)},
        "archive_gc_prune": {"command_id": ID, "after_id": string(256), "limit": integer(1, 32), "min_age_ms": integer(3600000, 315360000000), "digest": string(64)},
        "restore_preview": {"workflow_id": ID},
        "restore_settle": {"command_id": ID, "workflow_id": ID, "expected_revision": integer(), "expected_epoch": integer(), "receipt_ref": ID},
        "scope_status": {}, "scope_retire": {"command_id": ID},
        "scope_expire": {"command_id": ID, "limit": integer(1, 8)},
        "retention_expire": {"after_id": string(256), "limit": integer(1, 8)},
        "service_status": {}, "service_configure": {"command_id": ID, "expected_revision": integer(), "state": {"enum": ["open", "draining"], "type": "string"}},
        "policy_set": {**REV, "min_age_ms": integer(0, 315360000000), "max_workflows": integer(0, 1000000),
                       "max_hot_workflows": integer(0, 1000000), "max_history_rows": integer(0, 1000000), "max_lifecycle_rows": integer(100, 1000000)},
        "archive_prepare": {**REV, "workflow_id": ID},
        "archive_prune": {**REV, "workflow_id": ID, "manifest_digest": string(64, 64)},
        "archive_read": {"workflow_id": ID}, "archive_list": life_page, "retention_candidates": life_page,
        "import_open": {"command_id": ID, "batch_id": ID, "source": ID, "unit_version": ID, "expected_rows": integer(1,4096)},
        "import_chunk": {"command_id": ID, "batch_id": ID, "chunk_id": ID, "rows": array(obj({"call_id": ID, "microunits": nullable_units, "tokens": nullable_units, "receipt_ref": ID}),1,64)},
        "import_preview": {"batch_id": ID},
        "import_activate": {"command_id": ID, "batch_id": ID, "digest": string(64,64)},
        "history_correct": {**REV, "call_id": ID, "microunits": nullable_units, "tokens": nullable_units, "receipt_ref": ID},
        "history_list": life_page, "restore_status": {},
        "restore_begin": {"command_id": ID, "expected_epoch": integer()},
        "restore_reconcile": {"command_id": ID, "expected_epoch": integer(), "receipt_ref": ID},
        "restore_open": {"command_id": ID, "expected_epoch": integer(), "receipt_ref": ID},
    }
    for action, fields in life_fields.items():
        role = "accounting" if action.startswith(("import_", "history_")) else "operator"
        if action in ["archive_read", "archive_list"]:
            role = "application or operator"
        add("lifecycle_" + action, "post", "/v1/lifecycle/" + action, body=obj(fields), role=role)
        paths["/v1/lifecycle/" + action]["post"]["x-client-module"] = "Loom.Client.Lifecycle"

    # Where the host takes deployments (Loom.Server.Deployments); 404 elsewhere.
    version_key = array(ID, 2, 2)
    operation_settings = obj({
        "effect": enum("read_only", "billable", "idempotent_mutation", "uncertain_mutation"),
        "lease_ms": integer(3000, 600000), "automatic_retry": BOOL, "journaled": BOOL,
        "recovery": obj({"billable": enum("retry", "suspend"), "uncertain": enum("suspend", "reconcile"),
                         "on_unresolved": enum("suspend", "fail", "surface")}, ["billable", "uncertain", "on_unresolved"])},
        ["effect", "lease_ms", "automatic_retry", "journaled", "recovery"])
    every = ["workflows", "operations", "dry_run"]
    add("deployment_list", "get", "/v1/deployments")
    add("deployment_get", "get", "/v1/deployments/{name}/{version}")
    add("deployment_deploy", "post", "/v1/deployments", role="operator", body=obj({
        "workflows": array({"$ref": "#/components/schemas/WorkflowDefinition"}, 0, 100),
        "operations": {"type": "object", "additionalProperties": operation_settings,
                       "description": "How workers' operations run, by name@version. One that a workflow names and nothing configures gets the defaults."},
        "dry_run": BOOL}, every))
    add("deployment_retire", "post", "/v1/deployments/retire", role="operator", body=obj({
        "workflows": array(version_key, 0, 1000), "operations": array(version_key, 0, 1000), "dry_run": BOOL}, every))
    for path, method, summary in [
            ("/v1/deployments", "get", "List the deployed workflow versions and operations"),
            ("/v1/deployments/{name}/{version}", "get", "Read a deployed workflow version with its definition"),
            ("/v1/deployments", "post", "Deploy workflow versions to the running server. A version never changes: changed content needs a new definition_version. A refusal changes nothing and lists every problem"),
            ("/v1/deployments/retire", "post", "Stop new runs of workflow versions ([name, version] pairs) deployed over the API. Their runs go on")]:
        paths[path][method].update({"x-client-module": "Loom.Client.Deployments", "summary": summary})
    paths["/v1/deployments"]["post"]["requestBody"]["x-max-bytes"] = 1048576

    worker_identity = {"workflow_id": ID, "attempt_id": ID, "claim_id": ID}
    for action in ["get", "configure"]:
        fields = {"pool": ID}
        if action == "configure":
            fields.update({**REV, "limit": integer(0, 1024), "application_limit": integer(0, 1024),
                           "account_limit": integer(0, 1024), "rate_limit": integer(1, 1000000),
                           "window_ms": integer(100, 86400000),
                           "accounts": array(obj({"application": ID, "tenant": ID, "weight": integer(1, 100)}), 1, 64)})
        add("pool_" + action, "post", "/v1/pools/" + action, body=obj(fields), role="operator")
        paths["/v1/pools/" + action]["post"]["x-client-module"] = "Loom.Client.Pools"
    for action in ["runtime_prepare", "runtime_bound", "runtime_stopped", "runtime_status"]:
        fields = dict(worker_identity)
        if action != "runtime_status":
            fields["session_id"] = ID
        if action == "runtime_stopped":
            fields["receipt_ref"] = ID
        add("worker_" + action, "post", "/v1/worker/" + action, body=obj(fields), role="worker")
        paths["/v1/worker/" + action]["post"]["x-client-module"] = "Loom.Client.Worker"
    for action in ["get", "prepare", "activate", "release"]:
        fields = {"resource_id": ID}
        if action != "get":
            fields.update(command_id=ID, expected_fence=integer())
        if action == "prepare":
            fields.update(holder_id=ID, ttl_ms=integer(1, 300000))
        if action in ["activate", "release"]:
            fields["receipt_ref"] = ID
        add("lease_" + action, "post", "/v1/leases/" + action, body=obj(fields))
        paths["/v1/leases/" + action]["post"]["x-client-module"] = "Loom.Client.Leases"
    # A reservation may take shared rate limit units with it (429 rate_limited otherwise).
    rate_limit = obj({"limiter": string(128, 1), "units": integer(1, 1000000000), "limit_key": ID,
                      "settle": enum("tokens")}, ["limit_key", "settle"])
    for action, extra, optional in [
            ("reserve_usage", {"max_microunits": integer(), "max_tokens": integer(),
                               "rate_limits": array(rate_limit, 1, 8)}, ["rate_limits"]),
            ("capture_usage", {"microunits": integer(), "tokens": integer(), "receipt_ref": ID}, []),
            ("usage_status", {}, [])]:
        add("worker_" + action, "post", "/v1/worker/" + action,
            body=obj({**worker_identity, "call_id": ID, **extra}, optional), role="worker")
        paths["/v1/worker/" + action]["post"]["x-client-module"] = "Loom.Client.Worker"
    # wait_ms: hold a signal that comes before its step waits until it does.
    add("signal", "post", "/v1/runs/{id}/signals", body=obj({**REV, "step_id": ID,
        "signal_name": ID, "value": JSON_VALUE, "wait_ms": integer(0, 60000), "wait_key": ID},
        ["wait_ms", "wait_key"]))
    add("send_message", "post", "/v1/runs/{id}/messages", body=obj({"message_id": ID, "value": JSON_VALUE}))
    # Virtual time on a development server (Loom.Server.Dev); 404 elsewhere.
    add("dev_time", "get", "/v1/dev/time")
    add("dev_advance_time", "post", "/v1/dev/time/advance", body=obj({"ms": integer(0, 31536000000)}))
    add("dev_skip_time", "post", "/v1/dev/time/skip", body=obj({"workflow_id": ID}, optional=("workflow_id",)))
    # Injected faults for failure tests (Loom.Testing.inject_fault) on a development server.
    add("dev_inject_fault", "post", "/v1/dev/faults",
        body=obj({"kind": enum("crash", "outcome", "lose_lease", "partition"), "key": string(256, 1),
                  "at": enum("before_call", "after_call", "after_commit"), "outcome": enum("uncertain", "failed"),
                  "step": ID, "workflow_id": ID, "attempt": integer(1, 100), "times": integer(1, 1000000),
                  "duration_ms": integer(1, 31536000000)},
                 ["key", "at", "outcome", "step", "workflow_id", "attempt", "times", "duration_ms"]))
    add("dev_faults", "get", "/v1/dev/faults")
    add("dev_clear_faults", "post", "/v1/dev/faults/clear", body=obj({}))
    for path in ["/v1/dev/time", "/v1/dev/time/advance", "/v1/dev/time/skip", "/v1/dev/faults",
                 "/v1/dev/faults/clear"]:
        for operation in paths[path].values():
            operation["x-client-module"] = "Loom.Client.Dev"
    add("worker_inventory", "get", "/v1/workers")
    paths["/v1/workers"]["get"]["x-client-module"] = "Loom.Client.Worker"
    for action in ["presence", "discover", "pending", "claim", "start", "heartbeat", "complete", "status"]:
        fields = {"workflow_id": ID} if action == "pending" else dict(worker_identity)
        optional = []
        if action == "presence":
            fields = {"session_id": ID, "sequence": integer(1),
                      "operations": array(obj({"operation": ID, "version": ID}), 1, 32),
                      "max_concurrency": integer(1, 1024), "active": integer(0, 1024)}
        placement = {"labels": {"type": "object", "maxProperties": 16,
                                "additionalProperties": string(128, 1)},
                     "worker_instance": ID, "build_id": ID}
        if action == "discover":
            fields = {"operations": array(obj({"operation": ID, "version": ID}), 1, 32),
                      "after_id": string(), "limit": integer(1, 64), "wait_ms": integer(0, 25000), **placement}
            optional = ["after_id", "limit", "wait_ms", "labels", "worker_instance", "build_id"]
        if action == "claim":
            fields.update(placement)
            optional = ["labels", "worker_instance", "build_id"]
        if action == "heartbeat":
            fields["sequence"] = integer(1)
        if action == "complete":
            fields.update(outcome=enum("completed", "failed", "cancelled", "uncertain", "yielded"), output=JSON_VALUE,
                          receipt_ref=ID, usage_microunits=integer(), retryable=BOOL,
                          retry_after_ms=integer(0, 86400000))
            fields["progress"] = obj({"candidate_digest": {**string(64, 64), "pattern": "^[0-9a-f]{64}$"},
                                      "progress_digest": {**string(64, 64), "pattern": "^[0-9a-f]{64}$"},
                                      "decision": enum("repair", "satisfied")})
            # Push evidence: how an endpoint answered, sent by Loom's own push dispatcher.
            fields["push"] = obj({"endpoint": ID, "invocations": integer(1, 100000),
                                  "result": enum("completed", "lost", "unreachable"),
                                  "status": {"type": ["integer", "null"], "minimum": 100, "maximum": 599},
                                  "latency_ms": integer(0, 86400000),
                                  "error": {"type": ["string", "null"], "maxLength": 200}},
                                 ["status", "latency_ms", "error"])
            optional = ["usage_microunits", "progress", "retryable", "retry_after_ms", "push"]
        add("worker_" + action, "post", "/v1/worker/" + action, body=obj(fields, optional), role="worker")
        paths["/v1/worker/" + action]["post"]["x-client-module"] = "Loom.Client.Worker"
    effects = enum("read_only", "billable", "idempotent_mutation", "uncertain_mutation")
    add("worker_journal_begin", "post", "/v1/worker/journal_begin",
        body=obj({**worker_identity, "key": ID,
                  "kind": enum("call", "sleep", "wait", "spawn", "join", "respond", "event", "continue", "token",
                               "receive", "rate_limit", "rate_limit_settle", "patch", "ask",
                               "memory_get", "memory_list", "memory_put", "memory_delete", "wait_any", "score"), "effect": effects,
                  "input": JSON_VALUE, "duration_ms": integer(1, MAX_WAIT_MS), "until_unix_ms": integer(),
                  "signal_name": ID, "timeout_ms": integer(0, MAX_WAIT_MS), "child": ID, "detached": BOOL, "output_schema": JSON_VALUE, "keys": array(ID, 1, 64),
                  # ask: a question for a person, answered with POST /v1/runs/{run}/answers.
                  "question": JSON_VALUE, "answer_schema": JSON_VALUE,
                  # wait: a signal whose value does not satisfy it is refused.
                  "signal_schema": JSON_VALUE,
                  "event_type": string(200, 1), "filter": {"type": "array", "maxItems": 8},
                  # rate_limit: units from a shared limiter; rate_limit_settle: correct by actual units.
                  "limiter": string(128, 1), "limit_key": ID, "units": integer(0, 1000000000),
                  "wait_ms": integer(0, 60000), "acquired_key": ID,
                  # memory_get/put/delete: one key of a durable memory store in the run's scope.
                  "store": ID, "memory_key": ID, "value": JSON_VALUE, "expected_revision": integer(0),
                  # memory_put: keep the key for ttl_ms; memory_list: keys after `after` starting with `prefix`.
                  "ttl_ms": integer(1000, 315360000000), "prefix": string(256), "after": string(256),
                  "limit": integer(1, 100),
                  # score: score this run (name, number value, optional comment), once.
                  "name": ID, "comment": string(1024),
                  # wait_any: the first of these named branches (with timeout_ms): each a signal
                  # (with an optional schema), message: true, or an event (with an optional filter).
                  "branches": array(obj({"name": ID, "signal": ID, "schema": JSON_VALUE, "message": {"const": True},
                                         "event": string(200, 1), "filter": {"type": "array", "maxItems": 8},
                                         # child: the spawn key of a child run this step started.
                                         "child": ID},
                                        ["signal", "schema", "message", "event", "filter", "child"]), 1, 8),
                  # call: reuse a result recorded by another run for the same input.
                  "cache": obj({"ttl_ms": integer(1000, 2592000000), "name": ID}, ["name"]),
                  # call: hold it while this circuit breaker is open (reply state retry or yield).
                  "circuit_breaker": string(128, 1),
                  # call: its saga undo, run by the compensation run if the run does not finish.
                  "compensate": obj({"operation": string(128, 1), "operation_version": string(128, 1),
                                     "input": JSON_VALUE}, ["input"]),
                  # call: its own retries after it raises (journal_commit outcome retry).
                  "retry": obj({"max_attempts": integer(2, 100), "initial_delay_ms": integer(0, 86400000),
                                "backoff_factor": integer(1, 10), "max_delay_ms": integer(0, 86400000)},
                               ["initial_delay_ms", "backoff_factor", "max_delay_ms"])},
                 ["kind", "effect", "input", "duration_ms", "until_unix_ms", "signal_name", "timeout_ms", "child", "detached", "output_schema",
                  "question", "answer_schema", "signal_schema", "keys", "event_type", "filter", "limiter", "limit_key", "units", "wait_ms", "acquired_key", "store", "memory_key", "value", "expected_revision", "ttl_ms", "prefix", "after", "limit", "name", "comment", "branches", "cache",
                  "circuit_breaker", "compensate", "retry"]), role="worker")
    paths["/v1/worker/journal_begin"]["post"]["x-client-module"] = "Loom.Client.Worker"
    add("worker_journal_commit", "post", "/v1/worker/journal_commit",
        body=obj({**worker_identity, "key": ID, "outcome": enum("completed", "failed", "uncertain", "retry"), "result": JSON_VALUE,
                  "receipt_ref": ID}, ["result", "receipt_ref"]), role="worker")
    paths["/v1/worker/journal_commit"]["post"]["x-client-module"] = "Loom.Client.Worker"
    add("worker_stream_emit", "post", "/v1/worker/stream_emit",
        body=obj({**worker_identity, "channel": string(64, 1), "data": JSON_VALUE}, ["data"]), role="worker")
    paths["/v1/worker/stream_emit"]["post"]["x-client-module"] = "Loom.Client.Worker"
    # Queries: a worker long-polls for queries to its running attempts and answers them.
    add("worker_queries", "post", "/v1/worker/queries",
        body=obj({"attempts": array(obj(worker_identity), 1, 64), "wait_ms": integer(0, 20000)}, ["wait_ms"]),
        role="worker")
    paths["/v1/worker/queries"]["post"]["x-client-module"] = "Loom.Client.Worker"
    add("worker_query_answer", "post", "/v1/worker/query_answer",
        body=obj({**worker_identity, "query_id": ID, "result": JSON_VALUE,
                  "error": enum("unknown_query", "query_failed")}, ["result", "error"]), role="worker")
    paths["/v1/worker/query_answer"]["post"]["x-client-module"] = "Loom.Client.Worker"
    add("query", "post", "/v1/runs/{id}/queries",
        body=obj({"name": ID, "args": JSON_VALUE, "timeout_ms": integer(100, 30000)}, ["args", "timeout_ms"]))
    UPDATES = array(obj({"op": enum("set", "delete"), "key": string(128, 1), "value": JSON_VALUE}, ["value"]), 1, 32)
    add("worker_metadata", "post", "/v1/worker/metadata", body=obj({**worker_identity, "updates": UPDATES}), role="worker")
    paths["/v1/worker/metadata"]["post"]["x-client-module"] = "Loom.Client.Worker"
    add("update_metadata", "post", "/v1/runs/{id}/metadata", body=obj({"updates": UPDATES}))
    # The token is the authority: whoever holds it completes its one signal.
    add("complete_waitpoint", "post", "/v1/waitpoints/{token}",
        body=obj({"value": JSON_VALUE, "wait_ms": integer(0, 60000)}, ["wait_ms"]))
    paths["/v1/waitpoints/{token}"]["post"].update({"security": [],
        "x-service-role": "unauthenticated holder of a waitpoint token created by a journaled step",
        "x-native-authorization": "Delivers the token's signal as the run's own context, at most once"})
    # Third-party providers POST here; their signature is the authority.
    add("receive_webhook", "post", "/v1/webhooks/{name}")
    paths["/v1/webhooks/{name}"]["post"].update({
        "security": [], "x-client-module": "external",
        "x-service-role": "unauthenticated provider of a configured webhook source, verified by its signature",
        "x-native-authorization": "Publishes the event as the source's configured context with publish_event authority",
        "requestBody": {"required": True, "x-max-bytes": 1048576, "content": {
            "application/json": {"schema": {"description": "The provider's JSON body, verified as raw bytes"}},
            "application/x-www-form-urlencoded": {"schema": {"type": "object"}}}}})
    for action in ["live", "ready"]:
        add("service_" + action, "get", "/health/" + action)
        op = paths["/health/" + action]["get"]
        op.update({"x-client-module": "Loom.Client.Service", "security": [], "x-service-role": "unauthenticated minimal health probe", "x-native-authorization": "No operational data or mutation"})
        op["responses"]["503"]["content"]["application/json"]["schema"] = {"type": "object", "properties": {"ready": {"type": "boolean"}}}
    return {"openapi": "3.1.0", "info": {"title": "Loom HTTP API", "version": "1.0.0",
            "description": "Trusted credential scope; stable command identities and reviewed revisions. No executable uploads or caller-supplied context. Native policies remain authoritative. See API.md for recovery/receipt semantics and supported limits."},
            "security": [{"bearerAuth": []}], "paths": paths,
            "components": {"securitySchemes": {"bearerAuth": {"type": "http", "scheme": "bearer"}}, "schemas": RESPONSES},
            "x-client-consumers": {"subscribe": {"operationId": "events", "transport": "SSE acknowledged pages"}, "subscribe_activity": {"operationId": "activity", "transport": "SSE acknowledged pages"}}}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    content = json.dumps(generate(), indent=2, ensure_ascii=False) + "\n"
    if args.check:
        if not OUTPUT.exists() or OUTPUT.read_text() != content:
            raise SystemExit("OpenAPI differs; run scripts/generate_service_openapi.py")
        print("OpenAPI is current")
    else:
        OUTPUT.parent.mkdir(parents=True, exist_ok=True)
        OUTPUT.write_text(content)
        print(OUTPUT.relative_to(ROOT))
