# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import evaluate_authoring as evaluation


class EvaluationTest(unittest.TestCase):
    def test_preparation_never_calls_a_model_and_unconfigured_runs_fail_closed(self):
        with tempfile.TemporaryDirectory() as root, patch.object(evaluation.subprocess, 'Popen') as process:
            result = evaluation.prepare(Path(root) / 'protocol')
            self.assertEqual(result['model_requests'], 0)
            manifest = json.loads(Path(result['manifest']).read_text())
            self.assertEqual(len(manifest['cases']), 6)
            self.assertEqual({c['name'] for c in manifest['clients']}, {'codex', 'claude'})
            with self.assertRaises(AssertionError):
                evaluation.preflight(manifest)
            process.assert_not_called()

    def test_client_usage_is_observed_and_missing_usage_stays_missing(self):
        with tempfile.TemporaryDirectory() as root:
            trace = Path(root) / 'trace'
            trace.write_text(json.dumps({'type': 'item.completed', 'item': {'type': 'mcp_tool_call'}}) + '\n')
            self.assertEqual(evaluation.metrics(trace, 'codex'), {'tool_calls': 1, 'input_tokens': None, 'output_tokens': None})
            with trace.open('a') as stream:
                stream.write(json.dumps({'type': 'turn.completed', 'usage': {'input_tokens': 17, 'output_tokens': 4}}) + '\n')
            self.assertEqual(evaluation.metrics(trace, 'codex')['input_tokens'], 17)
            trace.write_text(json.dumps({'type': 'result', 'usage': {'input_tokens': 3, 'output_tokens': 4, 'cache_read_input_tokens': 5, 'cache_creation_input_tokens': 7}}) + '\n')
            self.assertEqual(evaluation.metrics(trace, 'claude')['input_tokens'], 15)
            trace.write_text('{}\n')
            self.assertIsNone(evaluation.metrics(trace, 'claude')['input_tokens'])


if __name__ == '__main__':
    unittest.main()
