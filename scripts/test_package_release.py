from __future__ import annotations

import subprocess
import tempfile
import unittest
from pathlib import Path
import os

SCRIPT = Path(__file__).with_name("package-release.sh")


class PackageReleaseTests(unittest.TestCase):
    def test_packages_flat_tvos_app_to_relative_output(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            app = root / "TVOSNetPlayer.app"
            app.mkdir()
            (app / "Info.plist").write_text("fixture")
            (app / "TVOSNetPlayer").write_bytes(b"synthetic macho")
            bin_dir = root / "bin"
            bin_dir.mkdir()
            plist = bin_dir / "plist"
            plist.write_text("#!/bin/sh\ncase \"$2\" in *CFBundleExecutable*) echo TVOSNetPlayer;; *) echo AppleTVSimulator;; esac\n")
            lipo = bin_dir / "lipo"
            lipo.write_text("#!/bin/sh\necho arm64\n")
            ditto = bin_dir / "ditto"
            ditto.write_text("#!/bin/sh\nprintf zip > \"$6\"\n")
            for tool in (plist, lipo, ditto):
                tool.chmod(0o755)
            out = root / "relative-out"
            env = os.environ | {"PLISTBUDDY": str(plist), "LIPO": str(lipo), "DITTO": str(ditto)}
            result = subprocess.run(
                [str(SCRIPT), "app", str(app), str(out), "arm64", "tvos-simulator"],
                cwd=root, env=env, text=True, capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            archive = out / "TVOSNetPlayer-tvos-simulator-arm64-unsigned.zip"
            self.assertTrue(archive.is_file())
            self.assertGreater(archive.stat().st_size, 0)

    def test_rejects_embedded_provisioning_profile(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            app = root / "bad.app"
            app.mkdir()
            (app / "Contents").mkdir()
            (app / "Contents/Info.plist").write_text("fixture")
            (app / "embedded.mobileprovision").touch()
            result = subprocess.run([str(SCRIPT), "app", str(app), temp, "arm64", "macos"], capture_output=True)
            self.assertIn(b"embedded provisioning profile", result.stderr)

    def test_rejects_symlink_named_as_embedded_provisioning_profile(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            app = root / "bad.app"
            app.mkdir()
            (app / "embedded.mobileprovision").symlink_to("missing-target")
            result = subprocess.run([str(SCRIPT), "app", str(app), temp, "arm64", "macos"], capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertIn(b"embedded provisioning profile", result.stderr)

    def test_rejects_unsupported_target_and_missing_payload(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            result = subprocess.run([str(SCRIPT), "app", temp, temp, "arm64", "ios"], capture_output=True)
            self.assertEqual(result.returncode, 2)
            result = subprocess.run([str(SCRIPT), "server", f"{temp}/missing", temp, "arm64", "linux"], capture_output=True)
            self.assertEqual(result.returncode, 1)

    def test_rejects_non_executable_server(self) -> None:
        with tempfile.TemporaryDirectory() as temp:
            payload = Path(temp) / "payload"
            payload.write_text("not a binary")
            result = subprocess.run([str(SCRIPT), "server", str(payload), temp, "arm64", "linux"], capture_output=True)
            self.assertEqual(result.returncode, 1)


if __name__ == "__main__":
    unittest.main()
