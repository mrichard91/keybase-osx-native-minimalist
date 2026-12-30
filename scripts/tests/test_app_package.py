import importlib.util
import json
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("app_package", Path(__file__).resolve().parents[1] / "check-app-package.py")
package = importlib.util.module_from_spec(spec)
spec.loader.exec_module(package)


class DeploymentTests(unittest.TestCase):
    def load_command(self, minimum, platform="1"):
        return f"/tmp/app:\nLoad command 0\n cmd LC_BUILD_VERSION\n platform {platform}\n minos {minimum}\n sdk 27.0\n".encode()

    def test_native_and_universal_supported_targets(self):
        self.assertEqual(package.check_deployment(self.load_command("13.0"), b"arm64\n", "13.0"), ["13.0"])
        universal = self.load_command("13.0") + self.load_command("12.0")
        self.assertEqual(len(package.check_deployment(universal, b"arm64 x86_64\n", "13.0")), 2)

    def test_hidden_higher_requirement_in_any_slice_is_rejected(self):
        for archs, commands in [(b"arm64", self.load_command("27.0")),
                                 (b"arm64 x86_64", self.load_command("13.0") + self.load_command("27.0"))]:
            with self.subTest(archs=archs), self.assertRaisesRegex(ValueError, "newer macOS"):
                package.check_deployment(commands, archs, "13.0")

    def test_missing_wrong_platform_or_malformed_metadata_is_rejected(self):
        for data, archs in [(b"", b"arm64"), (self.load_command("13.0", "2"), b"arm64"),
                            (self.load_command("bad"), b"arm64"), (self.load_command("13.0"), b"arm64 x86_64"),
                            (self.load_command("13.0"), b"unknown"), (self.load_command("13.0"), b"arm64 arm64")]:
            with self.subTest(data=data, archs=archs), self.assertRaises(ValueError):
                package.check_deployment(data, archs, "13.0")

    def test_legacy_macos_load_command(self):
        command = b"Load command 0\n cmd LC_VERSION_MIN_MACOSX\n version 13.0\n sdk 27.0\n"
        self.assertEqual(package.check_deployment(command, b"x86_64", "13.0"), ["13.0"])

    def test_every_frontend_architecture_requires_a_matching_native_backend(self):
        package.check_architecture_compatibility({"arm64"}, {"arm64"})
        package.check_architecture_compatibility({"arm64"}, {"arm64", "x86_64"})
        for frontend, backend in [({"arm64"}, {"x86_64"}), ({"arm64", "x86_64"}, {"arm64"})]:
            with self.subTest(frontend=frontend, backend=backend), self.assertRaisesRegex(ValueError, "native architecture"):
                package.check_architecture_compatibility(frontend, backend)

    def test_release_requires_publisher_timestamp_and_runtime(self):
        signed = (b"CodeDirectory v=20500 flags=0x10000(runtime)\n"
                  b"Authority=Developer ID Application: Fixture (ABCDEFGHIJ)\n"
                  b"TeamIdentifier=ABCDEFGHIJ\nTimestamp=Nov 9 2026\n")
        self.assertEqual(package.check_release_signature(signed), "ABCDEFGHIJ")
        for data in [b"Signature=adhoc\n", signed.replace(b"Developer ID Application", b"Apple Development"),
                     signed.replace(b"Timestamp=Nov 9 2026\n", b""), signed.replace(b"runtime", b"none"),
                     signed.replace(b"TeamIdentifier=ABCDEFGHIJ", b"TeamIdentifier=not set")]:
            with self.subTest(data=data), self.assertRaises(ValueError):
                package.check_release_signature(data)


class BackendManifestTests(unittest.TestCase):
    def manifest(self):
        return dict(schemaVersion=1, policy=1, upstream="a" * 40,
                    repository="https://github.com/keybase/client.git", binarySHA256="b" * 64,
                    patchSHA256="c" * 64, officialGoVersion="go1.27.3", goOS="darwin", goArch="arm64")

    def check(self, manifest, binary_hash="b" * 64):
        return package.check_manifest(json.dumps(manifest).encode(), binary_hash,
            upstream="a" * 40, patch_hash="c" * 64, go_version="go1.27.3")

    def test_helper_and_manifest_must_match_current_source_and_toolchain(self):
        self.assertEqual(self.check(self.manifest())["goArch"], "arm64")
        with self.assertRaisesRegex(ValueError, "hash does not match"):
            self.check(self.manifest(), binary_hash="d" * 64)
        for field, value in [("upstream", "d" * 40), ("patchSHA256", "d" * 64), ("officialGoVersion", "go1.27.1")]:
            manifest = self.manifest()
            manifest[field] = value
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "provenance"):
                self.check(manifest)

    def test_malformed_missing_duplicate_and_oversized_build_records_fail_closed(self):
        for field, value in [("policy", True), ("policy", 2), ("goArch", []), ("repository", []),
                             ("goOS", "linux"), ("upstream", ""), ("binarySHA256", "G" * 64)]:
            manifest = self.manifest()
            manifest[field] = value
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                self.check(manifest)
        for field in self.manifest():
            manifest = self.manifest()
            del manifest[field]
            with self.subTest(missing=field), self.assertRaises(ValueError):
                self.check(manifest)
        for data in (b'{"policy":1,"policy":1}', b" " * 4097):
            with self.assertRaises(ValueError):
                package.check_manifest(data, "b" * 64, upstream="a" * 40,
                                       patch_hash="c" * 64, go_version="go1.27.3")

    def test_metadata_must_be_present_bounded_regular_and_not_a_symlink(self):
        with tempfile.TemporaryDirectory(prefix="keybase-manifest-test-") as temporary:
            root = Path(temporary).resolve()
            manifest = root / "backend.json"
            with self.assertRaises(FileNotFoundError):
                package.bounded_read(manifest, 4096)
            manifest.write_bytes(b" " * 4097)
            with self.assertRaises(ValueError):
                package.bounded_read(manifest, 4096)
            link = root / "link.json"
            link.symlink_to(manifest)
            with self.assertRaises(ValueError):
                package.bounded_read(link, 4096)
            with self.assertRaises(ValueError):
                package.bounded_read(root, 4096)

    def test_developer_id_requirement_is_evaluated_as_requirement_text(self):
        # Without the leading "=", codesign looks for a requirement file of
        # that name and fails every signature, valid or not.
        import subprocess
        self.assertTrue(package.DEVELOPER_ID_REQUIREMENT.startswith("="))
        compiled = subprocess.run(["/usr/bin/csreq", "-r", package.DEVELOPER_ID_REQUIREMENT, "-t"],
                                  capture_output=True, text=True, timeout=15)
        self.assertEqual(compiled.returncode, 0, compiled.stderr)
        self.assertIn("1.2.840.113635.100.6.1.13", compiled.stdout)
        # An Apple system tool is validly signed but not by a Developer ID.
        result = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", package.DEVELOPER_ID_REQUIREMENT,
                                 "/usr/bin/true"], capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 3, result.stderr)
        self.assertIn("failed to satisfy", result.stderr)
