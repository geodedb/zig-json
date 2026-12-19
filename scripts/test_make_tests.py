"""Check that the JSON release qualification commands reach each Zig suite."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class MakeTestTargets(unittest.TestCase):
    def commands(self, target):
        plan = subprocess.check_output(
            ["make", "--no-print-directory", "-n", target], cwd=ROOT, text=True
        )
        return [
            line.split()[2]
            for line in plan.splitlines()
            if line.startswith("zig build ")
        ]

    def test_fast_suite(self):
        self.assertCountEqual(self.commands("test"), ["test", "test-data"])

    def test_conformance(self):
        self.assertCountEqual(
            self.commands("test-conformance"), ["test-accept", "test-schema"]
        )

    def test_full_suite(self):
        self.assertEqual(self.commands("test-all"), ["test-all"])

    def test_schema_failure_stops_conformance(self):
        with tempfile.TemporaryDirectory() as directory:
            zig = Path(directory) / "zig"
            zig.write_text(
                '#!/bin/sh\nif [ "$2" = test-schema ]; then echo schema-failed >&2; exit 1; fi\n'
            )
            zig.chmod(0o755)
            result = subprocess.run(
                ["make", "test-conformance"],
                cwd=ROOT,
                env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"]},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertIn("schema-failed", result.stderr)
            self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
