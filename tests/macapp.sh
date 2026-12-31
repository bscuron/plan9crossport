#!/bin/sh
# Validate a macOS installation from a native build or a cross build.
set -eu
python3 - "${1:-zig-out}" <<'PY'
from pathlib import Path
import filecmp
import plistlib
import sys
root = Path(sys.argv[1])
for name, binary in (("9term", "9term"), ("Plumb", "plumb")):
    contents = root / "mac" / (name + ".app") / "Contents"
    with (contents / "Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    assert info["CFBundleExecutable"] == binary
    assert info["CFBundlePackageType"] == "APPL"
    assert (contents / "Resources" / info["CFBundleIconFile"]).is_file()
    assert (contents / "PkgInfo").read_bytes().startswith(b"APPL")
    exe = contents / "MacOS" / binary
    assert exe.stat().st_mode & 0o111
    assert filecmp.cmp(root / "bin" / "9", exe, shallow=False)
    with exe.open("rb") as stream:
        assert stream.read(4) == bytes.fromhex("cffaedfe")
for name in ("spaceglenda.icns", "spaceglenda.png"):
    assert (root / "mac" / name).is_file()
PY
