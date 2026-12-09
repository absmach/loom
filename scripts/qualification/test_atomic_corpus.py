# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import hashlib
import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("corpus", Path(__file__).parents[1] / "check_atomic_corpus.py")
corpus = importlib.util.module_from_spec(spec)
spec.loader.exec_module(corpus)


class CorpusTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        content = b'{"fixture":true}\n'
        (self.root / "artifact.json").write_bytes(content)
        self.reference = {"path": "artifact.json", "sha256": hashlib.sha256(content).hexdigest(), "size_bytes": len(content)}
        self.case = {"id": "fixture", "scenarios": ["verified_generation"],
                     "provenance": {"kind": "synthetic", "source_revision": "fixture", "capture_ref": "fixture", "sanitization_review_ref": "fixture"},
                     "artifacts": {name: dict(self.reference) for name in corpus.REQUIRED}}

    def validate(self):
        path = self.root / "manifest.json"
        path.write_text(json.dumps({"schema_version": 1, "cases": [self.case]}))
        return corpus.validate(path)

    def test_synthetic_never_establishes_recorded_coverage_or_parity(self):
        report = self.validate()
        self.assertEqual(report["result"], "validated")
        self.assertEqual(report["missing_recorded_scenarios"], sorted(corpus.SCENARIOS))
        self.assertEqual(report["parity_execution"], "not_run")

    def test_tampered_or_missing_history_rejected(self):
        (self.root / "artifact.json").write_text("changed")
        with self.assertRaises(ValueError): self.validate()
        del self.case["artifacts"]["workspace_before"]
        with self.assertRaisesRegex(ValueError, "incomplete"): self.validate()

    def test_path_escape_and_symlinks_rejected(self):
        for name in ("../artifact.json", "/etc/passwd", "./artifact.json", "a\\b"):
            self.case["artifacts"]["input"]["path"] = name
            with self.assertRaises(ValueError): self.validate()
        (self.root / "link.json").symlink_to(self.root / "artifact.json")
        self.case["artifacts"]["input"]["path"] = "link.json"
        with self.assertRaisesRegex(ValueError, "symlink"): self.validate()

    def test_resumption_requires_private_checkpoint_pair(self):
        self.case["scenarios"] = ["resumed_conversation"]
        with self.assertRaisesRegex(ValueError, "checkpoints"): self.validate()


if __name__ == "__main__": unittest.main()
