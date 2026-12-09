# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Credential initialization must preserve the identity of a retained local stack."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import compose


class InitializationTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="loom-compose-init-")
        self.addCleanup(directory.cleanup)
        state = patch.object(compose, "STATE", Path(directory.name) / "state")
        state.start()
        self.addCleanup(state.stop)

    def test_credentials_survive_repeated_initialization_and_certificate_verifies(self):
        compose.initialize()
        original = {p.name: p.read_bytes() for p in compose.STATE.iterdir() if p.is_file()}
        compose.initialize()
        self.assertEqual(original, {p.name: p.read_bytes() for p in compose.STATE.iterdir() if p.is_file()})
        self.assertNotEqual(original["app.token"], original["worker.token"])
        for name in ("admin.password", "runtime.password", "app.token", "worker.token", "operator.token", "access/users"):
            self.assertEqual((compose.STATE / name).stat().st_mode & 0o077, 0)
        verify = ["openssl", "verify", "-CAfile", str(compose.STATE / "postgres-ca.crt"),
                  "-verify_hostname"]
        good = subprocess.run(verify + ["postgres", str(compose.STATE / "postgres.crt")], capture_output=True)
        bad = subprocess.run(verify + ["other-host", str(compose.STATE / "postgres.crt")], capture_output=True)
        self.assertEqual(good.returncode, 0)
        self.assertNotEqual(bad.returncode, 0)

    def test_missing_retained_secret_does_not_generate_a_replacement(self):
        compose.initialize()
        key = (compose.STATE / "app.token").read_bytes()
        (compose.STATE / "runtime.password").unlink()
        with self.assertRaisesRegex(RuntimeError, "restore the existing credentials"):
            compose.initialize()
        self.assertFalse((compose.STATE / "runtime.password").exists())
        self.assertEqual((compose.STATE / "app.token").read_bytes(), key)

    def test_an_older_stack_gains_what_is_new_and_keeps_what_it_has(self):
        compose.initialize()
        shutil.rmtree(compose.STATE / "workflows")
        shutil.rmtree(compose.STATE / "access")
        for name in ("operations.env", "operator.token"):
            (compose.STATE / name).unlink()
        app = (compose.STATE / "app.token").read_bytes()
        (compose.STATE / "authoring").mkdir()
        (compose.STATE / "authoring/registered.json").write_text("{}")
        compose.initialize()
        self.assertEqual((compose.STATE / "app.token").read_bytes(), app)
        name, role, token = (compose.STATE / "access/users").read_text().splitlines()[1].split()
        self.assertEqual((name, role, len(token)), (compose.person(), "operator", 64))
        self.assertTrue((compose.STATE / "workflows/sample.json").is_file())
        self.assertTrue((compose.STATE / "workflows/registered.json").is_file())
        # Workflows of one's own are never mixed with the samples again.
        for file in (compose.STATE / "workflows").iterdir():
            file.unlink()
        (compose.STATE / "workflows/own.json").write_text("{}")
        compose.initialize()
        self.assertEqual([f.name for f in (compose.STATE / "workflows").iterdir()], ["own.json"])
        self.assertEqual((compose.STATE / "operations.env").stat().st_mode & 0o077, 0)
        before = (compose.STATE / "compose.env").read_text()
        first, second = compose.STATE / "workflows", compose.STATE / "access"
        compose.use_workflows(first)
        compose.use_workflows(second)
        compose.initialize()
        self.assertEqual((compose.STATE / "compose.env").read_text(), before + f"LOOM_WORKFLOWS={second}\n")
        with self.assertRaisesRegex(SystemExit, "No workflows folder"):
            compose.use_workflows(compose.STATE / "missing")

    def test_partial_initialization_is_not_overwritten(self):
        compose.STATE.mkdir()
        key = compose.STATE / "receipt.key"
        key.write_text("retained authority")
        with self.assertRaisesRegex(RuntimeError, "Incomplete initialization"):
            compose.initialize()
        self.assertEqual(key.read_text(), "retained authority")


if __name__ == "__main__":
    unittest.main()
