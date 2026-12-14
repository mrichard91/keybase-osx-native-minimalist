import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("app_build_info", Path(__file__).resolve().parents[1] / "app-build-info.py")
build_info = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build_info)


class BuildInfoTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="keybase-build-info-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        self.environment.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
        self.git("init", "--quiet")
        (self.root / "source.txt").write_text("inert source\n")
        self.git("add", "source.txt")
        self.git("commit", "--quiet", "-m", "inert fixture")
        self.revision = self.git("rev-parse", "HEAD").decode().strip()

    def git(self, *arguments):
        return subprocess.check_output(["/usr/bin/git", "-c", "core.hooksPath=/dev/null",
            "-c", "user.name=Build Fixture", "-c", "user.email=fixture@example.invalid",
            "-c", "commit.gpgsign=false", "-C", str(self.root), *arguments],
            env=self.environment, stderr=subprocess.DEVNULL, timeout=10)

    def test_clean_modified_and_untracked_sources_are_identified(self):
        clean = {build_info.REVISION_KEY: self.revision, build_info.STATE_KEY: "clean"}
        self.assertEqual(build_info.capture(self.root), clean)
        (self.root / "source.txt").write_text("changed source\n")
        self.assertEqual(build_info.capture(self.root)[build_info.STATE_KEY], "modified")
        self.git("checkout", "--", "source.txt")
        (self.root / "untracked.txt").write_text("new source\n")
        self.assertEqual(build_info.capture(self.root)[build_info.STATE_KEY], "modified")

    def test_archive_does_not_inherit_parent_repository(self):
        archive = self.root / "extracted-source"
        archive.mkdir()
        self.assertEqual(build_info.capture(archive), build_info.unavailable())

    def test_git_environment_cannot_redirect_source_identification(self):
        with patch.dict(os.environ, {"GIT_DIR": "/nonexistent", "GIT_WORK_TREE": "/nonexistent",
                                    "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.fsmonitor",
                                    "GIT_CONFIG_VALUE_0": "/nonexistent"}):
            self.assertEqual(build_info.capture(self.root),
                {build_info.REVISION_KEY: self.revision, build_info.STATE_KEY: "clean"})

    def test_hidden_index_flags_cannot_claim_clean_source(self):
        self.git("update-index", "--assume-unchanged", "source.txt")
        (self.root / "source.txt").write_text("hidden modification\n")
        self.assertEqual(build_info.capture(self.root)[build_info.STATE_KEY], "modified")

    def test_build_keeps_modified_marker_and_rejects_changed_head(self):
        before = build_info.capture(self.root)
        (self.root / "source.txt").write_text("changed source\n")
        self.assertEqual(build_info.finish(self.root, before)[build_info.STATE_KEY], "modified")
        modified = build_info.capture(self.root)
        self.git("checkout", "--", "source.txt")
        self.assertEqual(build_info.finish(self.root, modified)[build_info.STATE_KEY], "modified")
        self.git("commit", "--quiet", "--allow-empty", "-m", "new fixture revision")
        with self.assertRaisesRegex(ValueError, "Source revision changed"):
            build_info.finish(self.root, before)

    def test_unknown_source_never_gains_post_build_revision(self):
        self.assertEqual(build_info.finish(self.root, build_info.unavailable()), build_info.unavailable())

    def test_metadata_file_rejects_untrusted_values_and_symlinks(self):
        metadata = self.root / "metadata.json"
        for info in ({build_info.STATE_KEY: "clean", build_info.REVISION_KEY: "main"},
                     {build_info.STATE_KEY: "clean", build_info.REVISION_KEY: self.revision + "\n"},
                     {build_info.STATE_KEY: "unavailable", "extra": "value"},
                     {build_info.STATE_KEY: True, build_info.REVISION_KEY: self.revision}):
            with self.subTest(info=info):
                metadata.write_text(json.dumps(info))
                with self.assertRaises(ValueError):
                    build_info.load(metadata)
        metadata.write_text("x" * 4097)
        with self.assertRaisesRegex(ValueError, "bounded regular file"):
            build_info.load(metadata)
        metadata.unlink()
        metadata.symlink_to(self.root / "source.txt")
        with self.assertRaises(OSError):
            build_info.load(metadata)


if __name__ == "__main__":
    unittest.main()
