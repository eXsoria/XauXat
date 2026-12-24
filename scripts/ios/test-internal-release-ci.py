"""Offline test of the narrow internal release gate."""
import runpy
import unittest
from pathlib import Path

gate = runpy.run_path(str(Path(__file__).with_name("internal-release-ci.py")))
REQUIRED = gate["REQUIRED"]
evaluate = gate["evaluate_jobs"]
validate = gate["validate_run"]


def job(name, status="completed", conclusion="success"):
    return {"name": name, "status": status, "conclusion": conclusion}


class DeviceGate(unittest.TestCase):
    def setUp(self):
        self.jobs = [job(name) for name in sorted(REQUIRED)]
        self.sha = "a" * 40
        self.run = dict(head_sha=self.sha, head_branch="xauxat/main", event="push",
                        path=".github/workflows/xauxat-ios.yml")

    def test_exact_source(self):
        validate(self.run, self.sha)
        for key, value in [("head_sha", "b"*40), ("head_branch", "feature"),
                           ("event", "pull_request"), ("path", "other.yml")]:
            with self.assertRaises(ValueError):
                validate({**self.run, key: value}, self.sha)

    def test_optional_ui_is_not_a_device_blocker(self):
        self.jobs += [job("Private stickers and soundboard", conclusion="failure"),
                      job("Latest iOS Simulator (arm64 launch)", "queued", None)]
        self.assertEqual(evaluate(self.jobs, "in_progress"), ("ready", []))

    def test_each_required_job_must_succeed(self):
        for i, original in enumerate(self.jobs):
            for bad in [job(original["name"], "queued", None),
                        job(original["name"], conclusion="failure"),
                        job(original["name"], conclusion="cancelled")]:
                changed = self.jobs[:i] + [bad] + self.jobs[i+1:]
                self.assertNotEqual(evaluate(changed, "in_progress")[0], "ready")
            missing = self.jobs[:i] + self.jobs[i+1:]
            self.assertEqual(evaluate(missing, "completed")[0], "blocked")
        with self.assertRaises(ValueError):
            evaluate(self.jobs + [self.jobs[0]], "completed")


if __name__ == "__main__":
    unittest.main()
