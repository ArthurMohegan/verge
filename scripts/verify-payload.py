#!/usr/bin/env python3
"""Verify the staged Windows/Linux sidecars, including local build overrides."""

import hashlib
import json
import os
from pathlib import Path
import sys


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            result.update(chunk)
    return result.hexdigest()


if __name__ == "__main__":
    stage, target = Path(sys.argv[1]), sys.argv[2]
    suffix = ".exe" if "windows" in target else ""
    assets = Path(__file__).resolve().parents[1] / "assets"
    flavor = os.environ.get("VERGE_CORE_FLAVOR", "standard")
    if flavor not in ("standard", "smart"):
        sys.exit(f"Unsupported VERGE_CORE_FLAVOR: {flavor}")
    expected_mihomo_manifest = assets / ("mihomo-smart" if flavor == "smart" else "mihomo") / "manifest.json"
    staged_mihomo_manifest = stage / "sidecar" / "manifest.json"
    if staged_mihomo_manifest.read_bytes() != expected_mihomo_manifest.read_bytes():
        sys.exit(f"sidecar/manifest.json does not match the {flavor} Mihomo manifest")
    for project, name in (("mihomo", "sidecar/verge-mihomo"), ("tap", "bin/verge-tapd")):
        manifest_path = staged_mihomo_manifest if project == "mihomo" else assets / project / "manifest.json"
        manifest = json.loads(manifest_path.read_bytes())
        expected = manifest["targets"][target]["executable_sha256"]
        if digest(stage / (name + suffix)) != expected:
            sys.exit(f"{name} does not match its pinned SHA-256 for {target}")

    if "windows" in target:
        # Query the same icon groups Windows uses for shortcuts to the executable.
        import ctypes

        extract = ctypes.windll.shell32.ExtractIconExW
        extract.argtypes = [ctypes.c_wchar_p, ctypes.c_int, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint]
        extract.restype = ctypes.c_uint
        count = extract(str(stage / "verge-gpui.exe"), -1, None, None, 0)
        if count in (0, 0xFFFFFFFF):
            sys.exit("Windows could not find an application icon in verge-gpui.exe")

    helper = stage / "helper" / ("verge-helper" + suffix)
    helper.with_suffix(".sha256").write_bytes((digest(helper) + "\n").encode("ascii"))
