"""Compile/run the actual AppDelegate's termination gate without AppKit/UI."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="cet-host-termination-") as directory:
    binary = Path(directory) / "termination"
    subprocess.run([
        "xcrun", "swiftc", "-swift-version", "5", "-parse-as-library",
        "-D", "CET_HOST_TERMINATION_TESTS",
        str(root / "app/macos/Runner/AppDelegate.swift"),
        str(root / "app/macos/RunnerTests/HostTerminationTests.swift"),
        "-o", str(binary),
    ], check=True)
    subprocess.run([str(binary)], check=True)
