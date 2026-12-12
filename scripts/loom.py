#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""JSON CLI and stdio MCP entry point over the same Loom tool catalogue."""
import json
import sys
from loom_tools import TOOLS, MAX_BYTES, ToolError, call, list_tools, read_json

VERSIONS = ("2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05")


def serve():
    initialized = False
    negotiated = False
    while True:
        raw = sys.stdin.buffer.readline(MAX_BYTES + 1)
        if not raw:
            return
        request = None
        try:
            if len(raw) > MAX_BYTES:
                # Drain this one oversized frame without allocating its remainder.
                while raw and not raw.endswith(b"\n"):
                    raw = sys.stdin.buffer.readline(MAX_BYTES + 1)
                raise ValueError("frame_limit")
            request = json.loads(raw)
            if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
                raise ValueError("invalid_request")
            if "id" in request and (isinstance(request["id"], bool) or not isinstance(request["id"], (str, int, float, type(None)))):
                raise ValueError("invalid_request_id")
            method = request["method"]
            params = request.get("params", {})
            if not isinstance(params, dict):
                raise ValueError("invalid_params")
            if "id" not in request:
                if method == "notifications/initialized" and negotiated:
                    initialized = True
                continue
            if method == "initialize" and not negotiated:
                if not isinstance(params.get("protocolVersion"), str) or not isinstance(params.get("clientInfo"), dict) or not isinstance(params.get("capabilities"), dict):
                    raise ValueError("invalid_params")
                version = params["protocolVersion"]
                result = {"protocolVersion": version if version in VERSIONS else VERSIONS[0],
                          "capabilities": {"tools": {"listChanged": False}},
                          "serverInfo": {"name": "loom", "version": "0.5.0"},
                          "instructions": "Start with loom_dev_schema and loom_dev_discover. Preserve command IDs and reviewed revisions. Host credentials determine authority."}
                negotiated = True
            elif method == "ping":
                result = {}
            elif not initialized:
                raise ValueError("not_initialized")
            elif method == "tools/list":
                cursor = params.get("cursor", "0")
                if not isinstance(cursor, str) or not cursor.isdecimal():
                    raise ValueError("invalid_params")
                offset = int(cursor)
                tools = list_tools()
                if offset > len(tools):
                    raise ValueError("invalid_params")
                # Keep discovery bounded even when operation schemas are large.
                result = {"tools": tools[offset:offset + 5]}
                if offset + 5 < len(tools):
                    result["nextCursor"] = str(offset + 5)
            elif method == "tools/call":
                name = params.get("name")
                if not isinstance(name, str):
                    raise ValueError("invalid_params")
                value, failed = call(name, params.get("arguments", {}))
                result = {"content": [{"type": "text", "text": json.dumps(value)}], "isError": failed}
                if isinstance(value, dict):
                    result["structuredContent"] = value
            else:
                reply({"jsonrpc": "2.0", "id": request["id"], "error": {"code": -32601, "message": "Method not found"}})
                continue
            reply({"jsonrpc": "2.0", "id": request["id"], "result": result})
        except (ValueError, TypeError, RecursionError):
            # Malformed notifications have no response; parse errors have null ID.
            if (isinstance(request, dict) and "id" not in request and request.get("jsonrpc") == "2.0"
                    and isinstance(request.get("method"), str)):
                continue
            identifier = request.get("id") if isinstance(request, dict) else None
            if isinstance(identifier, bool) or not isinstance(identifier, (str, int, float, type(None))):
                identifier = None
            reply({"jsonrpc": "2.0", "id": identifier,
                   "error": {"code": -32700 if request is None else -32600, "message": "Invalid request"}})


def reply(value):
    print(json.dumps(value, separators=(",", ":")), flush=True)


def main(argv):
    if argv == ["mcp"]:
        serve()
        return 0
    if argv == ["tools"]:
        reply({"tools": [{"name": t["name"], "description": t["description"]} for t in list_tools()]})
        return 0
    if len(argv) == 2 and argv[0] == "tools":
        entries = {t["name"]: t for t in list_tools()}
        if argv[1] in entries:
            reply(entries[argv[1]])
            return 0
    if len(argv) == 3 and argv[0] == "call":
        try:
            if argv[2] == "-":
                raw = sys.stdin.buffer.read(MAX_BYTES + 1)
                if len(raw) > MAX_BYTES:
                    raise ValueError()
                arguments = json.loads(raw)
            else:
                arguments = read_json(argv[2])
            result, failed = call(argv[1], arguments)
        except (OSError, ValueError, ToolError):
            result, failed = {"error": {"code": "invalid_arguments_file"}}, True
        reply(result)
        return int(failed)
    reply({"error": {"code": "usage", "commands": ["tools [NAME]", "call NAME ARGUMENTS.json|-", "mcp"]}})
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
