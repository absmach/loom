# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Deploying workflows to a running dev server (set LOOM_DEV_URL; see scripts/check_python_worker.py)."""

import os
import sys
import unittest
import uuid

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))

from loom_worker import Client, LoomError, Worker  # noqa: E402

URL = os.environ.get("LOOM_DEV_URL")


@unittest.skipUnless(URL, "LOOM_DEV_URL is not set")
class DeploymentsTest(unittest.TestCase):
    def test_a_workflow_is_deployed_run_and_retired(self):
        client, name = Client(URL, "dev"), f"python/{uuid.uuid4().hex[:8]}"

        def definition(steps=1):
            return {"schema_version": 1, "name": name, "definition_version": "1", "policy_version": "1",
                "limits": {"max_steps": steps, "max_attempts": 1, "max_duration_ms": 60000,
                           "max_output_bytes": 4096, "max_cost_microunits": 0},
                "steps": [{"id": "ask", "kind": "operation", "dependencies": [], "operation": "sdk.deployed",
                           "operation_version": "1", "input": {}}]}

        settings = {"sdk.deployed@1": {"effect": "billable"}}
        self.assertEqual(len(client.deploy([definition()], settings, dry_run=True)["deployed"]), 1)
        with self.assertRaises(LoomError) as missing:
            client.deployment(name, "1")
        self.assertEqual(missing.exception.status, 404)
        self.assertEqual(client.deploy([definition()], settings)["deployed"][0]["name"], name)
        self.assertEqual(client.deploy([definition()])["deployed"], [])
        self.assertEqual(client.deployment(name, "1")["definition"]["limits"]["max_steps"], 1)
        self.assertIn(name, [w["name"] for w in client.deployments()["workflows"]])

        with self.assertRaises(LoomError) as refused:
            client.deploy([definition(steps=2)])
        self.assertEqual(refused.exception.code, "deployment_refused")
        self.assertEqual(refused.exception.body["error"]["problems"][0]["problem"], "version_changed")

        run = client.submit(uuid.uuid4().hex, name, "1", {})
        worker = Worker(Client(URL, "dev-worker"), {("sdk.deployed", "1"): lambda ctx: {"ok": True}},
                        name=f"py-{uuid.uuid4().hex[:6]}")
        while not worker.run_once():
            pass
        self.assertEqual(client.wait_for(run)["status"], "completed")
        self.assertEqual(client.retire([(name, "1")])["retired"][0]["name"], name)
        with self.assertRaises(LoomError) as gone:
            client.submit(uuid.uuid4().hex, name, "1", {})
        self.assertEqual(gone.exception.code, "unknown_workflow")


if __name__ == "__main__":
    unittest.main()
