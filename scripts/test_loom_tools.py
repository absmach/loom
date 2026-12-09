# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Protocol, authority and replay tests; no model or provider calls."""
import contextlib
import io
import json
import os
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch
from jsonschema import Draft202012Validator
import loom_tools as tools


class ToolsTest(unittest.TestCase):
    def test_complete_generated_contract_and_recursive_authoring_schema(self):
        self.assertEqual(len(tools.ROUTES), sum(len(v) for v in tools.SPEC['paths'].values()))
        for name, (_, path) in tools.ROUTES.items():
            declared = set(tools.TOOLS[name]['inputSchema']['properties'].get('path', {}).get('properties', {}))
            self.assertEqual(set(re.findall(r'\{([^}]+)\}', path)), declared)
        for tool in tools.TOOLS.values():
            Draft202012Validator.check_schema(tool['inputSchema'])
        source = json.loads((tools.ROOT / 'packages/loom_authoring/priv/templates/agentic/workflow.json').read_text())
        schema = tools.TOOLS['loom_api_validate_definition']['inputSchema']
        Draft202012Validator(schema).validate({'body': {'definition': source}})
        source['steps'][2]['definition']['steps'][0]['operation_version'] = 0
        self.assertTrue(list(Draft202012Validator(schema).iter_errors({'body': {'definition': source}})))

    def test_invalid_and_denied_tools_do_not_invoke_transport(self):
        with patch.object(tools, 'http_call') as http:
            with patch.dict(os.environ, {'LOOM_TOOL_ALLOWLIST': 'loom_api_get'}):
                value, failed = tools.call('loom_api_submit', {'body': {}})
                self.assertTrue(failed)
                self.assertEqual(value['error']['code'], 'tool_unavailable')
            self.assertTrue(tools.call('loom_api_get', {'path': {'run': 'x'}, 'token': 'secret'})[1])
            self.assertTrue(tools.call('loom_api_get', {'path': {'run': ''}})[1])
            http.assert_not_called()

    def test_workspace_escape_and_local_code_require_host_configuration(self):
        with tempfile.TemporaryDirectory() as root, patch.dict(os.environ, {'LOOM_WORKSPACE': root, 'LOOM_ALLOW_LOCAL_CODE': '0'}):
            for file in ('../private.json', '/etc/passwd'):
                result, failed = tools.call('loom_dev_validate', {'file': file})
                self.assertTrue(failed)
                self.assertEqual(result['error']['code'], 'outside_workspace')
            Path(root, 'link').symlink_to('/etc')
            self.assertTrue(tools.call('loom_dev_validate', {'file': 'link/passwd'})[1])
            self.assertEqual(tools.call('loom_dev_test', {'file': 'workflow.json'})[0]['error']['code'], 'local_code_not_enabled')

    def test_http_exact_replay_rotating_credentials_no_redirect_and_bounded_errors(self):
        calls = []
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass
            def do_GET(self):
                calls.append((self.path, self.headers['Authorization'], None))
                if self.path.endswith('/redirect'):
                    self.send_response(302)
                    self.send_header('Location', '/v1/runs/leaked')
                    self.end_headers()
                else:
                    self.send_response(403)
                    self.end_headers()
                    self.wfile.write(b'{"error":{"code":"forbidden"}}')
            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                calls.append((self.path, self.headers['Authorization'], body))
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b'{"receipt":"stable"}')
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory() as root:
                token = Path(root, 'token'); token.write_text('first')
                with patch.dict(os.environ, {'LOOM_URL': f'http://127.0.0.1:{server.server_port}', 'LOOM_TOKEN_FILE': str(token)}):
                    args = {'body': {'command_id': 'stable', 'host_run_id': 'host', 'workflow': 'test', 'version': '1', 'input': {}}}
                    first = tools.call('loom_api_submit', args)
                    self.assertFalse(first[1], first)
                    token.write_text('rotated')
                    self.assertEqual(tools.call('loom_api_submit', args), first)
                    self.assertEqual(calls[0][2], calls[1][2])
                    self.assertEqual(calls[1][1], 'Bearer rotated')
                    self.assertTrue(tools.call('loom_api_get', {'path': {'run': 'a/b?x'}})[1])
                    self.assertEqual(calls[-1][0], '/v1/runs/a%2Fb%3Fx')
                    before = len(calls)
                    self.assertTrue(tools.call('loom_api_get', {'path': {'run': 'redirect'}})[1])
                    self.assertEqual(len(calls), before + 1)
        finally:
            server.shutdown(); server.server_close(); thread.join()

    def test_mcp_handshake_pagination_errors_and_cli_parity(self):
        proc = subprocess.Popen([sys.executable, str(tools.ROOT / 'scripts/loom.py'), 'mcp'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        def send(method, params=None, id=1):
            req = {'jsonrpc': '2.0', 'method': method, 'params': params or {}}
            if id is not None:
                req['id'] = id
            proc.stdin.write(json.dumps(req) + '\n'); proc.stdin.flush()
            if id is not None:
                return json.loads(proc.stdout.readline())
        try:
            proc.stdin.write('{"jsonrpc":"2.0","unexpected":true}\n'); proc.stdin.flush()
            invalid = json.loads(proc.stdout.readline())
            self.assertEqual(invalid['error']['code'], -32600)
            self.assertIsNone(invalid['id'])
            proc.stdin.write('{"jsonrpc":"2.0","id":{},"method":"ping"}\n'); proc.stdin.flush()
            self.assertIsNone(json.loads(proc.stdout.readline())['id'])
            self.assertIn('error', send('tools/list'))
            init = send('initialize', {'protocolVersion': '2025-11-25', 'clientInfo': {'name': 'contract-test', 'version': '1'}, 'capabilities': {}})
            self.assertEqual(init['result']['protocolVersion'], '2025-11-25')
            send('notifications/initialized', id=None)
            found, cursor = [], None
            while True:
                result = send('tools/list', {'cursor': cursor} if cursor else {})['result']
                found += result['tools']
                cursor = result.get('nextCursor')
                if not cursor:
                    break
            self.assertEqual(found, tools.list_tools())
            result = send('tools/call', {'name': 'loom_api_get', 'arguments': {}})['result']
            self.assertTrue(result['isError'])
            self.assertEqual(result['structuredContent'], tools.call('loom_api_get', {})[0])
            self.assertIn('error', send('tools/unknown'))
            self.assertEqual(send('ping')['result'], {})
        finally:
            proc.stdin.close(); proc.wait(timeout=5); proc.stdout.close()


if __name__ == '__main__':
    unittest.main()
