import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import release_assets as release


class ReleaseRecoveryTest(unittest.TestCase):
    def test_tag_is_idempotent_and_never_retargeted(self):
        with tempfile.TemporaryDirectory() as tmp:
            previous = Path.cwd()
            try:
                os.chdir(tmp)
                release.run("git", "init", "--bare", "remote")
                release.run("git", "clone", "remote", "work")
                os.chdir("work")
                def commit():
                    release.run("git", "-c", "user.name=test", "-c",
                                "user.email=test@example.com", "commit",
                                "--allow-empty", "-m", "candidate")
                    return release.run("git", "rev-parse", "HEAD")
                sha = commit()
                release.ensure_tag("v1.2.3", sha)
                release.ensure_tag("v1.2.3", sha)
                with self.assertRaisesRegex(ValueError, "another commit"):
                    release.ensure_tag("v1.2.3", commit())
                self.assertEqual(release.run("git", "rev-parse", "v1.2.3^{}"), sha)
            finally:
                os.chdir(previous)

    def test_interrupted_upload_resumes_and_published_assets_are_preserved(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            for platform in ("linux-x64", "windows-x64", "ios", "macos", "android"):
                (directory / f"mssql-tls-{platform}.zip").write_bytes(platform.encode())
            stored = {"isDraft": True, "assets": []}
            uploaded = []
            interrupted = True

            def gh(*args):
                nonlocal interrupted
                if args[1] == "api":
                    return "v1.2.3"
                if args[2] == "view":
                    return json.dumps(stored)
                if args[2] == "upload":
                    if len(uploaded) == 2 and interrupted:
                        interrupted = False
                        raise ConnectionError("interrupted")
                    path = Path(args[-1])
                    self.assertNotIn(path.name, uploaded)
                    uploaded.append(path.name)
                    stored["assets"].append({"name": path.name,
                        "digest": "sha256:" + hashlib.sha256(path.read_bytes()).hexdigest()})
                else:
                    self.assertEqual(args[2], "edit")
                    stored["isDraft"] = False
                return ""

            with patch.object(release, "run", gh):
                with self.assertRaises(ConnectionError):
                    release.upload("v1.2.3", directory)
                self.assertTrue(stored["isDraft"])
                release.upload("v1.2.3", directory)
                release.upload("v1.2.3", directory)
                self.assertFalse(stored["isDraft"])
                self.assertEqual(len(uploaded), 5)
                stored["assets"][0]["digest"] = "wrong"
                with self.assertRaisesRegex(ValueError, "mismatched"):
                    release.upload("v1.2.3", directory)

    def test_preflight_rejects_conflict_or_incomplete_public_release(self):
        expected = {"one.zip": "sha256:good", "two.zip": "sha256:other"}
        with self.assertRaisesRegex(ValueError, "mismatched"):
            release.missing_assets({"isDraft": True, "assets": [
                {"name": "one.zip", "digest": "bad"}]}, expected)
        with self.assertRaisesRegex(ValueError, "missing"):
            release.missing_assets({"isDraft": False, "assets": []}, expected)
