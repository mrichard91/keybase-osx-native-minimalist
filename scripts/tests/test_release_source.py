import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

spec = importlib.util.spec_from_file_location("release_source", Path(__file__).resolve().parents[1] / "check-release-source.py")
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseSourceTests(unittest.TestCase):
    def fixture_repository(self, root, label):
        root.mkdir()
        environment = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
        environment.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
        def git(*args):
            return subprocess.check_output(["/usr/bin/git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-C", str(root), *args],
                env=environment, text=True, stderr=subprocess.DEVNULL).strip()
        git("init", "-q")
        (root / "source.txt").write_text(label + "\n")
        git("add", "source.txt")
        git("commit", "-q", "-m", label)
        return git, git("rev-parse", "HEAD")

    def test_git_environment_cannot_redirect_source_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            root, other = Path(directory) / "actual", Path(directory) / "other"
            _, expected = self.fixture_repository(root, "actual")
            _, other_commit = self.fixture_repository(other, "other")
            with mock.patch.dict(os.environ, {"GIT_DIR": str(other / ".git"), "GIT_WORK_TREE": str(other),
                                             "GIT_INDEX_FILE": str(other / ".git/index")}):
                release.check_source(root, expected)
                with self.assertRaises(ValueError):
                    release.check_source(root, other_commit)
                (root / "source.txt").write_text("changed build input\n")
                with self.assertRaises(ValueError):
                    release.check_source(root, expected)

    def test_hidden_index_flags_cannot_label_changed_source_clean(self):
        for flag in ("--assume-unchanged", "--skip-worktree"):
            with self.subTest(flag=flag), tempfile.TemporaryDirectory() as directory:
                root = Path(directory) / "repo"
                git, expected = self.fixture_repository(root, "original")
                git("update-index", flag, "source.txt")
                (root / "source.txt").write_text("changed build input\n")
                self.assertEqual(git("status", "--porcelain=v1"), "")
                with self.assertRaisesRegex(ValueError, "index flags"):
                    release.check_source(root, expected)

    def test_changed_source_or_head_cannot_label_a_validated_release(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            def git(*args):
                return subprocess.check_output(["/usr/bin/git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                                                "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "-C", str(root), *args],
                                               text=True, stderr=subprocess.DEVNULL).strip()
            git("init", "-q")
            source = root / "source.txt"
            source.write_text("validated\n")
            git("add", "source.txt")
            git("commit", "-q", "-m", "fixture")
            expected = git("rev-parse", "HEAD")
            release.check_source(root, expected)
            source.write_text("changed\n")
            with self.assertRaises(ValueError):
                release.check_source(root, expected)
            git("add", "source.txt")
            git("commit", "-q", "-m", "other commit")
            with self.assertRaises(ValueError):
                release.check_source(root, expected)
            current = git("rev-parse", "HEAD")
            (root / "untracked.txt").write_text("unexpected\n")
            with self.assertRaises(ValueError):
                release.check_source(root, current)

    def test_short_or_injected_commit_is_rejected(self):
        for expected in ("main", "64f088d", "a" * 40 + ";other", ""):
            with self.subTest(expected=expected), self.assertRaises(ValueError):
                release.check_source(Path("/unneeded"), expected)
