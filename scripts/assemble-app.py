#!/usr/bin/env python3
"""Assemble and verify a fresh app before replacing an inactive output bundle."""
from __future__ import annotations

import argparse
import importlib.util
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import sys
import tempfile
import uuid

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("assembly_surface", SCRIPTS / "check-backend-surface.py")
surface = importlib.util.module_from_spec(spec)
spec.loader.exec_module(surface)
build_spec = importlib.util.spec_from_file_location("app_build_info", SCRIPTS / "app-build-info.py")
build_info = importlib.util.module_from_spec(build_spec)
build_spec.loader.exec_module(build_info)


class AssemblyError(Exception):
    pass


def regular_file(path: Path) -> None:
    if not stat.S_ISREG(path.lstat().st_mode):
        raise AssemblyError(f"Assembly input must be a regular file: {path.name}")


def copy_resource_bundle(source: Path, destination: Path) -> None:
    if not stat.S_ISDIR(source.lstat().st_mode):
        raise AssemblyError("The expected resource bundle must be a regular directory")
    names = {"NOTICE-emoji.txt", "emoji-aliases.json", "emoji-shortcodes.json"}
    if {entry.name for entry in source.iterdir()} != names:
        raise AssemblyError("Resource bundle contains missing or unexpected files")
    for name in names:
        regular_file(source / name)
    destination.mkdir()
    for name in sorted(names):
        shutil.copy2(source / name, destination / name)


def target_is_active(output: Path) -> bool:
    # comm reports executable names only, never arguments or account input.
    # Failure to inspect processes stops publication instead of guessing.
    data = surface.bounded_run(["/bin/ps", "-ww", "-axo", "comm="],
        environment={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"},
        label="Active app inspection", timeout=10, output_limit=4 * 1024 * 1024)
    prefix = str(output) + os.sep
    for line in data.decode("utf-8", errors="surrogateescape").splitlines():
        executable = line.strip()
        if executable.startswith("/") and str(Path(executable).resolve()).startswith(prefix):
            return True
    return False


def validate_output(output: Path) -> None:
    if output.is_symlink() or (output.exists() and not output.is_dir()):
        raise AssemblyError("Output must be an app directory, never a symbolic link or file")


def publish(stage: Path, output: Path) -> Path | None:
    backup = None
    if output.exists():
        backup = output.with_name(f"{output.stem}.previous-{uuid.uuid4().hex[:12]}.app")
        output.rename(backup)
    try:
        # The verified complete bundle becomes visible in one filesystem rename.
        stage.rename(output)
    except BaseException:
        if backup is not None and not os.path.lexists(output):
            try:
                backup.rename(output)
            except OSError as error:
                raise AssemblyError(f"Publication failed; the prior app remains at {backup}") from error
        raise
    return backup


def assemble(project: Path, binary_directory: Path, output: Path, *, verify,
             is_active=target_is_active, source_info=None) -> tuple[Path, Path | None]:
    # Direct assembly of an arbitrary existing binary has no known provenance.
    # build-app.sh supplies a snapshot taken before compiling that binary.
    source_info = build_info.finish(project, source_info) if source_info is not None else build_info.unavailable()
    if not output.is_absolute() or output.suffix != ".app" or any(ord(ch) < 32 or ord(ch) == 127 for ch in str(output)):
        raise AssemblyError("Output must be an absolute .app path without control characters")
    validate_output(output)
    output.parent.mkdir(parents=True, exist_ok=True)
    output = output.parent.resolve(strict=True) / output.name
    validate_output(output)
    lock = output.parent / f".{output.name}.assembly-lock"
    try:
        lock.mkdir(mode=0o700)
    except FileExistsError as error:
        raise AssemblyError("Another assembly is running, or an interrupted assembly left its lock directory") from error
    try:
        if is_active(output):
            raise AssemblyError("Quit the app and its backend before replacing this output bundle")
        with tempfile.TemporaryDirectory(prefix=f".{output.stem}-staging-", dir=output.parent) as temporary:
            stage = Path(temporary) / output.name
            for name in ("MacOS", "Helpers", "Resources"):
                (stage / "Contents" / name).mkdir(parents=True)
            files = {
                binary_directory / "KeybaseMinimal": "MacOS/KeybaseMinimal",
                project / "build/backend/keybase-minimalist": "Helpers/keybase-minimalist",
                project / "build/backend/backend.json": "Resources/backend.json",
                project / "build/backend/THIRD-PARTY-NOTICES.txt": "Resources/THIRD-PARTY-NOTICES.txt",
                project / "LICENSE": "Resources/PROJECT-LICENSE.txt",
            }
            for source, name in files.items():
                regular_file(source)
                target = stage / "Contents" / name
                shutil.copy2(source, target)
                # Build outputs made with mktemp are 0600. Another account on
                # the same Mac must be able to read the manifest it verifies.
                target.chmod(0o755 if name.startswith(("MacOS/", "Helpers/")) else 0o644)
            resource = "KeybaseMinimal_MinimalCore.bundle"
            copy_resource_bundle(binary_directory / resource, stage / "Contents/Resources" / resource)
            minimum = (project / ".macos-version").read_text().strip()
            if not re.fullmatch(r"[0-9]{1,3}\.[0-9]{1,3}", minimum):
                raise AssemblyError("Invalid pinned deployment target")
            info = {
                "CFBundleDevelopmentRegion": "en", "CFBundleExecutable": "KeybaseMinimal",
                "CFBundleIdentifier": "io.github.mrichard91.keybase-minimal",
                "CFBundleName": "Keybase Minimal", "CFBundleDisplayName": "Keybase Minimal",
                "CFBundlePackageType": "APPL", "CFBundleShortVersionString": "0.1.0",
                "CFBundleVersion": "1", "LSMinimumSystemVersion": minimum,
                "NSHighResolutionCapable": True, "NSPrincipalClass": "NSApplication",
                "KeybaseMinimalistBundledBackend": True,
            }
            info.update(source_info)
            (stage / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
            verify(stage)
            validate_output(output)
            if is_active(output):
                raise AssemblyError("The output app started during assembly; quit it before replacing it")
            backup = publish(stage, output)
            return output, backup
    finally:
        lock.rmdir()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary-dir", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--build-info", type=Path)
    args = parser.parse_args()
    release = os.environ.get("KEYBASE_MINIMAL_RELEASE", "0")
    identity = os.environ.get("KEYBASE_MINIMAL_SIGN_IDENTITY", "-")
    if release not in {"0", "1"} or (release == "1" and (not identity or identity == "-")):
        parser.error("Release assembly requires a Developer ID signing identity")

    def verify(stage: Path) -> None:
        environment = os.environ.copy()
        surface.bounded_run(["/usr/bin/codesign", "--force", "--options", "runtime",
            "--timestamp" if release == "1" else "--timestamp=none", "--sign", identity, str(stage)],
            environment=environment, label="Staged app signing", timeout=120, output_limit=64 * 1024)
        command = [sys.executable, str(SCRIPTS / "check-app-package.py"), "--app", str(stage)]
        if release == "1":
            command.append("--release")
        surface.bounded_run(command, environment=environment, label="Staged app verification",
            timeout=120, output_limit=64 * 1024)

    try:
        source_info = build_info.load(args.build_info) if args.build_info is not None else None
        output, backup = assemble(SCRIPTS.parent, args.binary_dir, args.output, verify=verify, source_info=source_info)
        if backup is not None:
            print(f"Preserved previous app: {backup}")
        print(output)
        return 0
    except (OSError, ValueError, AssemblyError, surface.SurfaceError) as error:
        parser.exit(1, f"App assembly stopped: {error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
