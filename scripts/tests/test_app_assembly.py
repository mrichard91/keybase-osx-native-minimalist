import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("app_assembly", Path(__file__).resolve().parents[1] / "assemble-app.py")
assembly = importlib.util.module_from_spec(spec)
spec.loader.exec_module(assembly)


class AssemblyTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="keybase-assembly-test-")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.project = self.root / "project"
        self.binaries = self.root / "binaries"
        self.output = self.root / "output/Keybase Minimal.app"
        for base, files in (
            (self.project, ["LICENSE", "build/backend/keybase-minimalist", "build/backend/backend.json",
                            "build/backend/THIRD-PARTY-NOTICES.txt"]),
            (self.binaries, ["KeybaseMinimal", "KeybaseMinimal_MinimalCore.bundle/emoji-aliases.json",
                             "KeybaseMinimal_MinimalCore.bundle/emoji-shortcodes.json",
                             "KeybaseMinimal_MinimalCore.bundle/NOTICE-emoji.txt",
                             "Unrelated.bundle/private-fixture"]),
            (self.output, ["Contents/Resources/stale-fixture"]),
        ):
            for name in files:
                path = base / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"INERT FIXTURE")
        (self.project / ".macos-version").write_text("13.0\n")

    def assemble(self, verify=lambda _: None, is_active=lambda _: False):
        return assembly.assemble(self.project, self.binaries, self.output, verify=verify, is_active=is_active)

    def assert_old_untouched(self):
        self.assertEqual((self.output / "Contents/Resources/stale-fixture").read_bytes(), b"INERT FIXTURE")
        self.assertFalse((self.output / "Contents/MacOS/KeybaseMinimal").exists())
        self.assertEqual(list(self.output.parent.glob(".*staging-*")), [])
        self.assertEqual(list(self.output.parent.glob("*.assembly-lock")), [])

    def test_fresh_assembly_excludes_stale_and_unrelated_resources_and_preserves_prior_app(self):
        def verify(stage):
            self.assertNotEqual(stage, self.output)
            self.assertTrue((self.output / "Contents/Resources/stale-fixture").exists())
            self.assertFalse((stage / "Contents/Resources/stale-fixture").exists())
            self.assertTrue((stage / "Contents/Resources/KeybaseMinimal_MinimalCore.bundle/emoji-aliases.json").is_file())
        output, backup = self.assemble(verify=verify)
        self.assertEqual(output, self.output)
        self.assertFalse((output / "Contents/Resources/stale-fixture").exists())
        self.assertFalse((output / "Contents/Resources/Unrelated.bundle").exists())
        self.assertEqual((backup / "Contents/Resources/stale-fixture").read_bytes(), b"INERT FIXTURE")

    def test_private_build_outputs_become_readable_by_other_accounts(self):
        for name in ("backend.json", "THIRD-PARTY-NOTICES.txt", "keybase-minimalist"):
            (self.project / "build/backend" / name).chmod(0o600)
        output, _ = self.assemble()
        modes = {name: (output / "Contents" / name).stat().st_mode & 0o777
                 for name in ("Resources/backend.json", "Resources/THIRD-PARTY-NOTICES.txt",
                              "Resources/PROJECT-LICENSE.txt", "Helpers/keybase-minimalist", "MacOS/KeybaseMinimal")}
        self.assertEqual(modes, {"Resources/backend.json": 0o644, "Resources/THIRD-PARTY-NOTICES.txt": 0o644,
                                 "Resources/PROJECT-LICENSE.txt": 0o644, "Helpers/keybase-minimalist": 0o755,
                                 "MacOS/KeybaseMinimal": 0o755})

    def test_failed_verification_preserves_previous_output(self):
        def reject(_):
            raise ValueError("synthetic verification failure")
        with self.assertRaisesRegex(ValueError, "synthetic verification"):
            self.assemble(verify=reject)
        self.assert_old_untouched()

    def test_provenance_is_embedded_before_signing_and_direct_assembly_is_unknown(self):
        captured = {assembly.build_info.REVISION_KEY: "a" * 40, assembly.build_info.STATE_KEY: "modified"}
        def verify(stage):
            info = plistlib.loads((stage / "Contents/Info.plist").read_bytes())
            self.assertEqual(info["CFBundleShortVersionString"], "0.1.0")
            self.assertEqual({key: info[key] for key in captured}, captured)
        with patch.object(assembly.build_info, "capture", return_value=captured):
            assembly.assemble(self.project, self.binaries, self.output, verify=verify,
                              is_active=lambda _: False, source_info=captured)
        def verify_unknown(stage):
            info = plistlib.loads((stage / "Contents/Info.plist").read_bytes())
            self.assertEqual(info[assembly.build_info.STATE_KEY], "unavailable")
            self.assertNotIn(assembly.build_info.REVISION_KEY, info)
        self.assemble(verify=verify_unknown)

    def test_changed_revision_preserves_previous_output(self):
        captured = {assembly.build_info.REVISION_KEY: "a" * 40, assembly.build_info.STATE_KEY: "clean"}
        current = {assembly.build_info.REVISION_KEY: "b" * 40, assembly.build_info.STATE_KEY: "clean"}
        with patch.object(assembly.build_info, "capture", return_value=current):
            with self.assertRaisesRegex(ValueError, "Source revision changed"):
                assembly.assemble(self.project, self.binaries, self.output, verify=lambda _: None,
                                  is_active=lambda _: False, source_info=captured)
        self.assert_old_untouched()

    def test_failed_publication_restores_previous_output(self):
        original = Path.rename
        def fail_stage(path, target):
            if "-staging-" in path.parent.name:
                raise OSError("synthetic publication failure")
            return original(path, target)
        with patch.object(Path, "rename", fail_stage), self.assertRaisesRegex(OSError, "synthetic publication"):
            self.assemble()
        self.assert_old_untouched()

    def test_active_app_is_refused_before_assembly_and_before_publication(self):
        for states in ([True], [False, True]):
            with self.subTest(states=states):
                answers = iter(states)
                with self.assertRaises(assembly.AssemblyError):
                    self.assemble(is_active=lambda _: next(answers))
                self.assert_old_untouched()

    def test_symbolic_link_output_is_never_followed(self):
        alias = self.root / "alias.app"
        alias.symlink_to(self.output, target_is_directory=True)
        with self.assertRaises(assembly.AssemblyError):
            assembly.assemble(self.project, self.binaries, alias, verify=lambda _: None, is_active=lambda _: False)
        self.assertTrue(alias.is_symlink())
        self.assert_old_untouched()

    def test_symbolic_links_in_resource_bundles_are_rejected(self):
        resource = self.binaries / "KeybaseMinimal_MinimalCore.bundle"
        for target in (self.project / "LICENSE", self.project / "build"):
            with self.subTest(target=target):
                link = resource / "unexpected-link"
                link.symlink_to(target, target_is_directory=target.is_dir())
                try:
                    with self.assertRaises(assembly.AssemblyError):
                        self.assemble()
                finally:
                    link.unlink()
                self.assert_old_untouched()

    def test_expected_resource_file_cannot_be_a_symlink(self):
        resource = self.binaries / "KeybaseMinimal_MinimalCore.bundle/emoji-aliases.json"
        resource.unlink()
        resource.symlink_to(self.project / "LICENSE")
        with self.assertRaises(assembly.AssemblyError):
            self.assemble()
        self.assert_old_untouched()

    def test_extra_file_inside_expected_bundle_is_rejected(self):
        (self.binaries / "KeybaseMinimal_MinimalCore.bundle/stale-private-fixture").write_text("INERT STALE DATA")
        with self.assertRaisesRegex(assembly.AssemblyError, "unexpected files"):
            self.assemble()
        self.assert_old_untouched()

    def test_active_process_check_uses_executable_paths_and_detects_backend(self):
        for executable in ("Contents/MacOS/KeybaseMinimal", "Contents/Helpers/keybase-minimalist"):
            data = f"/usr/bin/true\n{self.output / executable}\n".encode()
            with patch.object(assembly.surface, "bounded_run", return_value=data) as run:
                self.assertTrue(assembly.target_is_active(self.output))
                self.assertEqual(run.call_args.args[0], ["/bin/ps", "-ww", "-axo", "comm="])
        with patch.object(assembly.surface, "bounded_run", return_value=f"{self.output}.other/Contents/MacOS/KeybaseMinimal\n".encode()):
            self.assertFalse(assembly.target_is_active(self.output))


if __name__ == "__main__":
    unittest.main()
