"""Credential initialization must preserve the identity of a retained local stack."""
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
        for name in ("admin.password", "runtime.password", "app.token", "worker.token", "receipt.key"):
            self.assertEqual((compose.STATE / name).stat().st_mode & 0o077, 0)
        verify = ["openssl", "verify", "-CAfile", str(compose.STATE / "postgres-ca.crt"),
                  "-verify_hostname"]
        good = subprocess.run(verify + ["postgres", str(compose.STATE / "postgres.crt")], capture_output=True)
        bad = subprocess.run(verify + ["other-host", str(compose.STATE / "postgres.crt")], capture_output=True)
        self.assertEqual(good.returncode, 0)
        self.assertNotEqual(bad.returncode, 0)

    def test_missing_retained_secret_does_not_generate_a_replacement(self):
        compose.initialize()
        key = (compose.STATE / "receipt.key").read_bytes()
        (compose.STATE / "runtime.password").unlink()
        with self.assertRaisesRegex(RuntimeError, "restore the existing credentials"):
            compose.initialize()
        self.assertFalse((compose.STATE / "runtime.password").exists())
        self.assertEqual((compose.STATE / "receipt.key").read_bytes(), key)

    def test_an_older_stack_gains_the_workflows_folder_and_keeps_the_chosen_one(self):
        compose.initialize()
        (compose.STATE / "workflows").rmdir()
        (compose.STATE / "operations.env").unlink()
        compose.initialize()
        self.assertTrue((compose.STATE / "workflows").is_dir())
        self.assertEqual((compose.STATE / "operations.env").stat().st_mode & 0o077, 0)
        before = (compose.STATE / "compose.env").read_text()
        first, second = compose.STATE / "workflows", compose.STATE / "authoring"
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
