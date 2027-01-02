"""Run the native Azel suite from a SwiftPM products directory."""

import argparse
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
from typing import BinaryIO


def find_test_bundle(products: Path) -> Path:
    # Swift Build and the older SwiftPM driver name the bundle differently.
    bundles = sorted(products.glob("AzelMac*Tests.xctest"))
    if len(bundles) != 1:
        raise ValueError(
            f"Expected one Azel XCTest bundle in {products}, found {bundles}"
        )
    return bundles[0]


def sample_process(pid: int) -> None:
    with tempfile.TemporaryDirectory(dir=os.environ.get("RUNNER_TEMP")) as directory:
        trace = Path(directory) / "azel-xctest.sample"
        subprocess.run(
            ["sample", str(pid), "2", "-file", trace], timeout=15, check=True
        )
        print("\n".join(trace.read_text().splitlines()[:200]), flush=True)


def stream_results(tests: subprocess.Popen, output: BinaryIO) -> int:
    """Allow long suites, but sample XCTest after five minutes without progress."""
    while select.select([tests.stdout], [], [], 300)[0]:
        chunk = tests.stdout.read1(65536)
        if not chunk:
            return tests.wait(timeout=15)
        output.write(chunk)
        output.flush()

    sample_process(tests.pid)
    raise TimeoutError("The macOS test process stopped reporting progress.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "products", type=Path, help="Output of swift build --show-bin-path"
    )
    args = parser.parse_args()
    bundle = find_test_bundle(args.products)
    with subprocess.Popen(
        ["xcrun", "xctest", bundle],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        env={**os.environ, "NSUnbufferedIO": "YES"},
    ) as tests:
        try:
            return stream_results(tests, sys.stdout.buffer)
        finally:
            # Popen's context manager waits for the child, even after a
            # timeout or failed sample. Only stop the XCTest we launched.
            if tests.poll() is None:
                tests.kill()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, TimeoutError, subprocess.TimeoutExpired) as error:
        sys.exit(str(error))
