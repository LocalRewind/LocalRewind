"""Check independent build flags and an external profiler package path."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parent.parent
profiling_targets = {"RecorderProfiling", "ProfilerTelemetry"}

with tempfile.TemporaryDirectory(prefix="local-rewind-build-check-") as directory:
    shutil.copy2(root / "Package.swift", Path(directory) / "Package.swift")
    for flag, debug_flag in ((None, None), ("0", "0"), ("1", None), (None, "1"), ("1", "1")):
        debugging = debug_flag == "1"
        enabled = flag == "1"
        environment = dict(os.environ)
        environment.pop("LOCAL_REWIND_PROFILING", None)
        environment.pop("LOCAL_REWIND_DEBUGGING", None)
        environment["LOCAL_REWIND_PROFILER_PATH"] = str(root.parent / "stressTester")
        if debug_flag is not None:
            environment["LOCAL_REWIND_DEBUGGING"] = debug_flag
        if flag is not None:
            environment["LOCAL_REWIND_PROFILING"] = flag
        result = subprocess.run(
            ["swift", "package", "--package-path", directory, "dump-package"],
            env=environment, capture_output=True, text=True, check=True,
        )
        targets = {target["name"]: target for target in json.loads(result.stdout)["targets"]}
        app = targets["LocalRecorder"]
        dependencies = {item["product"][0] for item in app["dependencies"] if "product" in item}
        defines = [item["kind"].get("define", {}).get("_0") for item in app.get("settings", [])]
        assert ("LOCAL_REWIND_DEBUGGING" in defines) == debugging
        expected = profiling_targets if enabled else set()
        assert not profiling_targets & targets.keys()
        package_dependencies = json.loads(result.stdout)["dependencies"]
        local_packages = [item["fileSystem"][0] for item in package_dependencies if "fileSystem" in item]
        assert len(local_packages) == int(enabled)
        if enabled:
            assert local_packages[0]["path"] == str(root.parent / "stressTester")
        assert profiling_targets & dependencies == expected
        assert ("LOCAL_REWIND_PROFILING" in defines) == enabled

print("Profiling flag checks passed; the default manifest needs no stressTester folder.")
