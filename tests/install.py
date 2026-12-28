#!/usr/bin/env python3
"""Test the Badger installer with local release fixtures: python3 tests/install.py."""

import hashlib
import os
from pathlib import Path
import platform
import subprocess
import tempfile


INSTALLER = Path(__file__).resolve().parents[1] / "install.sh"
BASE = "https://github.com/thetombrider/badger/releases/latest/download"


def check_installer(root):
    home = root / "user home"
    home.mkdir()
    bin_dir = home / ".local" / "bin"
    dest = bin_dir / "badger"
    tools = root / "tools"
    tools.mkdir()
    release = root / "release"
    release.mkdir()
    os_name = {"Darwin": "macos", "Linux": "linux"}[platform.system()]
    arch = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x86_64"}[platform.machine()]
    asset = f"badger-{os_name}-{arch}"
    env = {**os.environ, "HOME": str(home), "PATH": f"{tools}:{os.defpath}",
           "TEST_RELEASE": str(release), "TEST_ASSET": asset, "TEST_BASE": BASE}
    curl = tools / "curl"
    curl.write_text('''#!/bin/sh
set -eu
while [ "$1" != --output ]; do shift; done
case $3 in
    "$TEST_BASE/$TEST_ASSET"|"$TEST_BASE/$TEST_ASSET.sha256")
        cp "$TEST_RELEASE/${3##*/}" "$2" ;;
    *) printf 'Unexpected download URL: %s\\n' "$3" >&2; exit 2 ;;
esac
''')
    curl.chmod(0o755)

    def fixture(version, *, valid=True):
        binary = f"#!/bin/sh\necho badger {version}\n".encode()
        (release / asset).write_bytes(binary)
        digest = hashlib.sha256(binary).hexdigest() if valid else "0" * 64
        (release / f"{asset}.sha256").write_text(f"{digest}  {asset}\n")

    def install(*args, error=None):
        # Feed the script through stdin as in the curl command.
        result = subprocess.run(["sh", "-s", "--", *args], input=INSTALLER.read_bytes(),
                                capture_output=True, env=env, timeout=5)
        if error is None:
            assert result.returncode == 0, result.stderr.decode()
            assert "export PATH=" in result.stdout.decode()
        else:
            assert result.returncode != 0 and error in result.stderr.decode(), result
        assert not list(bin_dir.glob(".badger-install.*")), "Installer left temporary files behind"

    def version():
        return subprocess.check_output([dest, "--version"], text=True, timeout=5).strip()

    fixture("1.0.0")
    install()
    assert version() == "badger 1.0.0"
    fixture("2.0.0")
    install(error="already exists")
    assert version() == "badger 1.0.0"
    fixture("2.0.0", valid=False)
    install("--replace", error="checksum mismatch")
    assert version() == "badger 1.0.0"
    fixture("2.0.0")
    (release / asset).unlink()
    install("--replace", error=f"Could not download {asset}.")
    assert version() == "badger 1.0.0"
    fixture("2.0.0")
    install("--replace")
    assert version() == "badger 2.0.0"
    dest.unlink()
    dest.symlink_to(root / "other-badger")
    install("--replace", error="Not a regular file")
    assert dest.is_symlink()


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="badger-install-test-") as tmp:
        check_installer(Path(tmp))
    print("Installer downloads, verifies, and replaces release assets safely.")
