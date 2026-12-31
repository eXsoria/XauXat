"""Simulator selection with installed and explicitly configured devices."""
import io
import json
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import patch


class SimulatorFixture(unittest.TestCase):
    def select(self, runtime="", device=""):
        script = Path(__file__).with_name("simulator-fixture.py")
        with patch.object(sys, "argv", [str(script), "iPhone 14 Pro", runtime, device]), \
                patch("subprocess.run") as listing, patch("sys.stdout", new_callable=io.StringIO) as output:
            listing.return_value.stdout = json.dumps({"runtimes": [
                {"identifier": key, "version": version, "name": "iOS " + version,
                 "supportedDeviceTypes": [{"name": name, "identifier": kind}]}
                for key, version, kind, name in [("r26", "26", "d14", "iPhone 14 Pro"),
                                                 ("r27", "27", "d17", "iPhone 17")]
            ]})
            with self.assertRaises(SystemExit) as result:
                runpy.run_path(str(script), run_name="__main__")
            if runtime and device:
                listing.assert_not_called()
            return result.exception.code, output.getvalue().strip()

    def test_selection(self):
        self.assertEqual(self.select(), (None, "r26 d14"))
        self.assertEqual(self.select("r27", "d17"), (None, "r27 d17"))
        self.assertEqual(self.select(device="d17"), (None, "r27 d17"))
        self.assertEqual(self.select("r26"), (None, "r26 d14"))
        self.assertIsNotNone(self.select("r27")[0])


if __name__ == "__main__":
    unittest.main()
