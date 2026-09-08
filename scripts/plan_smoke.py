#!/usr/bin/env python3
"""Exercise the real Loom HTTP admission boundary; no planner/model needed."""
import argparse
import json
from pathlib import Path
import urllib.error
import urllib.request
import uuid


def request(base, method, path, value=None):
    data = None if value is None else json.dumps(value).encode()
    req = urllib.request.Request(base + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        response = urllib.request.urlopen(req, timeout=10)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        return response.status, json.load(response)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="http://127.0.0.1:8080")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    plan = json.loads((root / "examples/plans/smoke.json").read_text())
    plan["plan_id"] = "smoke-" + uuid.uuid4().hex
    status, first = request(args.url, "POST", "/v1/jobs", plan)
    assert status == 201, (status, first)
    status, replay = request(args.url, "POST", "/v1/jobs", plan)
    assert status == 201 and replay["replayed"], (status, replay)
    assert first["project_id"] == replay["project_id"]
    changed = dict(plan, objective="Conflicting content")
    assert request(args.url, "POST", "/v1/jobs", changed)[0] == 409
    invalid = json.loads((root / "examples/plans/invalid-cycle.json").read_text())
    assert request(args.url, "POST", "/v1/jobs", invalid)[0] == 400
    status, snapshot = request(args.url, "GET", "/v1/jobs/" + first["project_id"])
    assert status == 200 and len(snapshot["tasks"]) == 2, (status, snapshot)
    assert request(args.url, "GET", "/v1/jobs/missing")[0] == 404
    print("Admission smoke passed: submit, replay, conflict, cycle rejection, query.")


if __name__ == "__main__":
    main()
