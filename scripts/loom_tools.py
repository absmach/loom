# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Shared CLI/MCP adapter. Public HTTP contracts only; no scheduler or implicit retries."""
import json
import os
from pathlib import Path
import subprocess
import signal
import urllib.error
import urllib.parse
import urllib.request
from jsonschema import Draft202012Validator

ROOT = Path(__file__).resolve().parents[1]
MAX_BYTES = 262144
SPEC = json.loads((ROOT / "packages/loom_server/priv/openapi.json").read_text())


def obj(properties, required=()):
    return {"type": "object", "properties": properties, "required": list(required), "additionalProperties": False}


TEXT = {"type": "string", "minLength": 1, "maxLength": 4096}
BOOL = {"type": "boolean"}
# Positional names, permitted options, and local file fields. A single registry
# drives CLI and MCP; callers cannot inject additional subprocess flags.
LOCAL = {
    "schema": ([], {}, []),
    "discover": ([], {"remote": BOOL, "limit": {"type": "integer", "minimum": 1, "maximum": 20}, "cursor": TEXT}, []),
    "scaffold": (["profile", "directory"], {}, ["directory"]),
    "validate": (["file"], {"remote": BOOL, "catalogue": TEXT}, ["file", "catalogue"]),
    "test": (["file"], {"catalogue": TEXT}, ["file", "catalogue"]),
    "register": (["file", "directory"], {"catalogue": TEXT}, ["file", "directory", "catalogue"]),
    "run": (["file"], {"input": TEXT, "command_id": TEXT, "host_run_id": TEXT}, ["file", "input"]),
    "inspect": (["run"], {"step": TEXT, "attempt": TEXT}, []),
    "diff": (["before", "after"], {}, ["before", "after"]),
    "package": (["file", "output"], {"remote": BOOL, "catalogue": TEXT}, ["file", "output", "catalogue"]),
    "promote": (["file"], {}, ["file"]),
    "deploy": (["file"], {}, ["file"]),
    "diagnose": (["run"], {}, []),
}
DESCRIPTIONS = {
    "test": "Execute trusted local operation.ex through public SDK fixtures. Requires host opt-in for local code.",
    "package": "Prepare a JSON artifact with exact definition and operation requirements for host review.",
    "promote": "Stage an artifact approved in host-owned policy. Does not activate the host or upload code.",
    "deploy": "Promote a reviewed artifact, invoke a host-configured activation command, and verify the live catalogue digest.",
    "diagnose": "Explain authorized snapshot evidence without retrying, approving or changing a run.",
    "register": "Write immutable JSON to a trusted development directory; host reload is separate.",
}


def deref(schema, stack=()):
    if isinstance(schema, list):
        return [deref(s, stack) for s in schema]
    if not isinstance(schema, dict):
        return schema
    if "$ref" in schema:
        ref = schema["$ref"]
        # Recursive definitions are not flattened: retain the same root components.
        if ref in stack or not ref.startswith("#/components/"):
            return schema
        target = SPEC
        for key in ref.removeprefix("#/").split("/"):
            target = target[key]
        return deref(target, stack + (ref,))
    return {k: deref(v, stack) for k, v in schema.items()}


def registry():
    result = {}
    for name, (pos, opts, _) in LOCAL.items():
        properties = {key: TEXT for key in pos} | opts
        if name == "scaffold":
            properties["profile"] = {"enum": ["coding", "document", "agentic"]}
        required = pos + (["command_id", "host_run_id"] if name == "run" else [])
        result["loom_dev_" + name] = {
            "name": "loom_dev_" + name, "description": DESCRIPTIONS.get(name, "Loom development: " + name),
            "inputSchema": obj(properties, required),
            "annotations": {"readOnlyHint": name in {"schema", "discover", "validate", "inspect", "diff", "diagnose"},
                            "destructiveHint": name not in {"schema", "discover", "validate", "inspect", "diff", "diagnose"},
                            "openWorldHint": True}}
    for path, methods in SPEC["paths"].items():
        for method, operation in methods.items():
            props = {}
            required = []
            for location in ("path", "query", "header"):
                fields, needed = {}, []
                for param in operation.get("parameters", []):
                    if param["in"] == location:
                        fields[param["name"]] = param.get("schema") or param["content"]["application/json"]["schema"]
                        if param.get("required"):
                            needed.append(param["name"])
                if fields:
                    props[location] = deref(obj(fields, needed))
                    if needed:
                        required.append(location)
            if "requestBody" in operation:
                props["body"] = deref(operation["requestBody"]["content"]["application/json"]["schema"])
                if operation["requestBody"].get("required"):
                    required.append("body")
            schema = obj(props, required)
            name = "loom_api_" + operation["operationId"]
            result[name] = {"name": name, "description": operation["summary"] + ". " +
                operation.get("x-service-role", "") + ". Preserve exact command IDs and revisions on replay.",
                "inputSchema": schema, "annotations": {"readOnlyHint": method == "get",
                "destructiveHint": method != "get", "openWorldHint": True}}
    return result


TOOLS = registry()
ROUTES = {"loom_api_" + op["operationId"]: (method, path)
          for path, methods in SPEC["paths"].items() for method, op in methods.items()}


class ToolError(Exception):
    def __init__(self, code, **details):
        self.result = {"schema_version": 1, "error": {"code": code, **details}}


def allowed(name):
    configured = os.environ.get("LOOM_TOOL_ALLOWLIST")
    return configured is None or name in configured.split(",")


def list_tools():
    return [tool for name, tool in TOOLS.items() if allowed(name)]


def read_json(path):
    with open(path, "rb") as stream:
        data = stream.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ToolError("input_limit_exceeded")
    return json.loads(data)


def bounded(value):
    if len(json.dumps(value).encode()) > MAX_BYTES:
        raise ToolError("response_limit_exceeded", outcome="unknown", message="Use smaller pages or exact attempt inspection; a command may already have been accepted.")
    return value


def call(name, arguments):
    try:
        if name not in TOOLS or not allowed(name):
            raise ToolError("tool_unavailable")
        if len(json.dumps(arguments).encode()) > MAX_BYTES:
            raise ToolError("input_limit_exceeded")
        errors = sorted(Draft202012Validator(TOOLS[name]["inputSchema"]).iter_errors(arguments), key=lambda e: str(e.path))
        if errors:
            raise ToolError("invalid_arguments", paths=[list(e.absolute_path) for e in errors[:16]])
        if name in ROUTES:
            return bounded(http_call(name, arguments)), False
        return local_call(name.removeprefix("loom_dev_"), arguments)
    except ToolError as error:
        return error.result, True
    except (OSError, ValueError, KeyError, TypeError, RecursionError):
        return {"schema_version": 1, "error": {"code": "tool_failed"}}, True


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def http_call(name, args):
    method, path = ROUTES[name]
    for key, value in args.get("path", {}).items():
        path = path.replace("{" + key + "}", urllib.parse.quote(value, safe=""))
    query = {k: json.dumps(v, separators=(",", ":")) if isinstance(v, (dict, list, bool)) else str(v)
             for k, v in args.get("query", {}).items()}
    if query:
        path += "?" + urllib.parse.urlencode(query)
    base = os.environ.get("LOOM_URL", "http://127.0.0.1:4117").rstrip("/")
    parsed = urllib.parse.urlsplit(base)
    if parsed.username or parsed.password or parsed.query or parsed.fragment or parsed.path not in ("", "/"):
        raise ToolError("invalid_host_url")
    if parsed.scheme != "https" and not (parsed.scheme == "http" and parsed.hostname in ("localhost", "127.0.0.1", "::1")):
        raise ToolError("tls_required")
    with open(os.environ["LOOM_TOKEN_FILE"]) as stream:
        token = stream.read(16385).strip()
    if len(token) > 16384 or "\n" in token or "\r" in token:
        raise ToolError("invalid_credential")
    headers = {"Authorization": "Bearer " + token, "Accept": "application/json"}
    headers.update(args.get("header", {}))
    data = None
    if method != "get":
        data = json.dumps(args.get("body", {}), separators=(",", ":")).encode()
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(base + path, data=data, headers=headers, method=method.upper())
    try:
        response = urllib.request.build_opener(NoRedirect).open(request, timeout=15)
    except urllib.error.HTTPError as error:
        with error:
            body = error.read(MAX_BYTES + 1)
        if len(body) > MAX_BYTES:
            raise ToolError("response_limit_exceeded", status=error.code)
        try:
            detail = json.loads(body)
        except ValueError:
            detail = {"code": "invalid_response"}
        raise ToolError("http_error", status=error.code, response=detail)
    except (urllib.error.URLError, TimeoutError, OSError):
        raise ToolError("transport_error", outcome="unknown", message="Inspect evidence or replay the identical command; no automatic retry occurred.")
    with response:
        body = response.read(MAX_BYTES + 1)
    if len(body) > MAX_BYTES:
        raise ToolError("response_limit_exceeded", outcome="unknown")
    try:
        return json.loads(body)
    except ValueError:
        raise ToolError("invalid_response", outcome="unknown")


def local_call(name, args):
    pos, opts, files = LOCAL[name]
    args = dict(args)
    root = Path(os.environ.get("LOOM_WORKSPACE", os.getcwd())).resolve()
    for key in files:
        if key in args:
            candidate = (root / args[key]).resolve()
            if not candidate.is_relative_to(root):
                raise ToolError("outside_workspace")
            args[key] = str(candidate)
    if name == "test" and os.environ.get("LOOM_ALLOW_LOCAL_CODE") != "1":
        raise ToolError("local_code_not_enabled")
    if name == "test":
        # A symlinked operation module must not escape the configured workspace.
        for sibling in ("operation.ex", "input.json", "fixtures.json"):
            if not (Path(args["file"]).parent / sibling).resolve().is_relative_to(root):
                raise ToolError("outside_workspace")
    argv = [name] + [args[key] for key in pos]
    for key in opts:
        if key in args:
            if isinstance(args[key], bool):
                if args[key]:
                    argv.append("--" + key.replace("_", "-"))
            else:
                argv += ["--" + key.replace("_", "-"), str(args[key])]
    try:
        # Spool build logs to disk rather than retain unlimited stdout in memory.
        import tempfile
        with tempfile.TemporaryFile() as output:
            env = dict(os.environ, LOOM_DEV_CWD=str(root))
            if name == "test":
                for key in ("LOOM_TOKEN_FILE", "LOOM_PROMOTION_POLICY_FILE"):
                    env.pop(key, None)
            process = subprocess.Popen(["mix", "loom.dev", *argv], cwd=ROOT / "packages/loom_authoring",
                env=env, stdout=output, stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                process.wait(timeout=60)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()
                raise
            length = output.tell()
            output.seek(max(0, length - MAX_BYTES - 1))
            lines = output.read(MAX_BYTES + 1).splitlines()
        result = json.loads(lines[-1])
    except subprocess.TimeoutExpired:
        raise ToolError("tool_timeout", outcome="unknown")
    except (IndexError, ValueError):
        raise ToolError("invalid_tool_response", outcome="unknown")
    return bounded(result), process.returncode != 0 or result.get("valid") is False or "error" in result
