import io
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from macos import run_tests


class NativeTestRunnerTests(unittest.TestCase):
    def test_accepts_either_bundle_name_but_never_picks_a_stale_build(self):
        with tempfile.TemporaryDirectory() as directory:
            products = Path(directory)
            (products / "UnrelatedTests.xctest").mkdir()
            with self.assertRaises(ValueError):
                run_tests.find_test_bundle(products)
            swift_build = products / "AzelMacTests.xctest"
            swift_build.mkdir()
            self.assertEqual(run_tests.find_test_bundle(products), swift_build)
            package = products / "AzelMacPackageTests.xctest"
            package.mkdir()
            with self.assertRaises(ValueError):
                run_tests.find_test_bundle(products)
            swift_build.rmdir()
            self.assertEqual(run_tests.find_test_bundle(products), package)

    def test_preserves_output_and_failing_exit_status(self):
        output = io.BytesIO()
        command = [
            sys.executable,
            "-c",
            "import sys; sys.stdout.buffer.write(b'x' * 70000); sys.exit(1)",
        ]
        with subprocess.Popen(command, stdout=subprocess.PIPE) as tests:
            self.assertEqual(run_tests.stream_results(tests, output), 1)
        self.assertEqual(output.getvalue(), b"x" * 70000)

    def test_stall_samples_and_stops_only_the_launched_process(self):
        with (
            patch.object(sys, "argv", ["run_tests.py", "products"]),
            patch.object(
                run_tests, "find_test_bundle", return_value=Path("AzelMacTests.xctest")
            ),
            patch.object(subprocess, "Popen") as launch,
            patch.object(run_tests.select, "select", return_value=([], [], [])),
            patch.object(run_tests, "sample_process") as sample,
        ):
            tests = launch.return_value.__enter__.return_value
            tests.poll.return_value = None
            with self.assertRaisesRegex(TimeoutError, "stopped reporting progress"):
                run_tests.main()
            sample.assert_called_once_with(tests.pid)
            tests.kill.assert_called_once_with()


if __name__ == "__main__":
    unittest.main()
