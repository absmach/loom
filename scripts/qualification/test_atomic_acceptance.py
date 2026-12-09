# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import importlib.util
from pathlib import Path
import unittest

spec = importlib.util.spec_from_file_location("acceptance", Path(__file__).parents[1] / "check_atomic_acceptance.py")
acceptance = importlib.util.module_from_spec(spec)
spec.loader.exec_module(acceptance)


class AcceptanceTest(unittest.TestCase):
    def reports(self):
        common = {"result": "passed", "cleanup": "passed", "atomic_source_sha256": "a" * 64,
                  "dependency_pins": {name: "b" * 40 for name in ("loom_client", "loom_airlock", "airlock")}}
        integration = dict(common, atomic_client="pinned", steps=[{"name": name, "passed": True} for name in (
            "atomic-fresh-migrate", "atomic-contracts", "atomic-precommit", "atomic-boundaries", "cohort-seed",
            "cohort-rollback", "cohort-verify", "accounting-verify-fresh-vm",
            "acceptance-seed", "acceptance-race", "acceptance-revoke", "acceptance-verify")])
        release = dict(common, image_id="sha256:" + "c" * 64, steps=[{"name": name, "passed": True} for name in (
            "build", "nonroot-writable-state", "fresh-migrations", "release-controls")])
        return integration, release

    def test_all_synthetic_checks_cannot_close_external_gates(self):
        integration, release = self.reports()
        integration.update(real_history_parity="passed", real_provider_cleanup="passed", real_provider_cost="passed")
        result = acceptance.summarize(integration, release)
        self.assertTrue(result["readiness_qualified"])
        self.assertFalse(result["production_cutover"])
        self.assertFalse(result["legacy_retirement_ready"])
        self.assertEqual(len(result["blockers"]), 5)

    def test_stale_source_and_local_overrides_do_not_qualify_release(self):
        integration, release = self.reports()
        integration["atomic_client"] = "local"
        release["atomic_source_sha256"] = "d" * 64
        result = acceptance.summarize(integration, release)
        self.assertFalse(result["readiness_qualified"])
        self.assertEqual(len(result["qualification_issues"]), 2)

    def test_missing_checks_and_image_identity_fail_closed(self):
        integration, release = self.reports()
        integration["steps"] = []
        release.pop("image_id")
        release["cleanup"] = "failed"
        self.assertFalse(acceptance.summarize(integration, release)["readiness_qualified"])


if __name__ == "__main__":
    unittest.main()
