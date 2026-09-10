import json


def status_reply(state):
    status = 200 if state == "ready" else 503
    body = {"protocol": "loom-health/1", "state": state, "ready": state == "ready"}
    return status, (json.dumps(body, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
