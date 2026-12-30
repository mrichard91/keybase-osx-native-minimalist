#!/usr/bin/env python3
"""Verify declared deployment targets against every native executable slice."""
from __future__ import annotations

import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import tempfile

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("package_surface", SCRIPTS / "check-backend-surface.py")
surface = importlib.util.module_from_spec(spec)
spec.loader.exec_module(surface)


def version(value: str) -> tuple[int, int, int]:
    match = re.fullmatch(r"([0-9]{1,3})\.([0-9]{1,3})(?:\.([0-9]{1,3}))?", value)
    if not match:
        raise ValueError("Invalid macOS deployment version")
    return tuple(int(part or 0) for part in match.groups())


def parse_architectures(architectures: bytes) -> set[str]:
    archs = architectures.decode("ascii", errors="strict").split()
    if not archs or len(set(archs)) != len(archs) or not set(archs) <= {"arm64", "x86_64"}:
        raise ValueError("Unexpected executable architecture")
    return set(archs)


def check_architecture_compatibility(frontend: set[str], backend: set[str]) -> None:
    if not frontend or not frontend <= backend:
        raise ValueError("Backend is missing a native architecture supported by the frontend")


def check_deployment(data: bytes, architectures: bytes, declared: str) -> list[str]:
    text = data.decode("utf-8", errors="strict")
    archs = parse_architectures(architectures)
    targets = []
    for block in re.split(r"(?m)^Load command [0-9]+\s*$", text):
        if re.search(r"\bcmd LC_BUILD_VERSION\b", block):
            platform = re.search(r"(?m)^\s*platform\s+(\S+)\s*$", block)
            minimum = re.search(r"(?m)^\s*minos\s+(\S+)\s*$", block)
            if not platform or platform[1] not in {"1", "macos"} or not minimum:
                raise ValueError("Executable is not a macOS deployment")
            targets.append(minimum[1])
        elif re.search(r"\bcmd LC_VERSION_MIN_MACOSX\b", block):
            minimum = re.search(r"(?m)^\s*version\s+(\S+)\s*$", block)
            if not minimum:
                raise ValueError("Missing executable minimum macOS version")
            targets.append(minimum[1])
    if len(targets) != len(archs):
        raise ValueError("Missing deployment metadata for an executable slice")
    if any(version(target) > version(declared) for target in targets):
        raise ValueError("An executable requires a newer macOS version than the app declares")
    return targets


def regular_stream(path: Path, limit: int):
    if path.resolve(strict=True) != path.absolute():
        raise ValueError("Package metadata and binaries cannot use symbolic links")
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        attributes = os.fstat(descriptor)
        if not stat.S_ISREG(attributes.st_mode) or not 0 < attributes.st_size <= limit:
            raise ValueError("Package input is not a bounded regular file")
        stream = os.fdopen(descriptor, "rb")
        descriptor = -1
        return stream
    finally:
        if descriptor >= 0:
            os.close(descriptor)


def bounded_read(path: Path, limit: int) -> bytes:
    with regular_stream(path, limit) as stream:
        data = stream.read(limit + 1)
    if len(data) > limit:
        raise ValueError("Package input exceeded its size limit")
    return data


def bounded_hash(path: Path, limit: int) -> str:
    digest = hashlib.sha256()
    total = 0
    with regular_stream(path, limit) as stream:
        while data := stream.read(1024 * 1024):
            total += len(data)
            if total > limit:
                raise ValueError("Package input exceeded its size limit")
            digest.update(data)
    return digest.hexdigest()


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("Duplicate build-record field")
        result[key] = value
    return result


def check_manifest(data: bytes, binary_hash: str, *, upstream: str, patch_hash: str, go_version: str) -> dict:
    if len(data) > 4096:
        raise ValueError("Bundled backend build record exceeded its size limit")
    manifest = json.loads(data, object_pairs_hook=unique_object)
    allowed = {"schemaVersion", "policy", "upstream", "repository", "binarySHA256",
               "patchSHA256", "officialGoVersion", "goOS", "goArch"}
    if (not isinstance(manifest, dict) or not set(manifest) <= allowed
            or type(manifest.get("policy")) is not int or manifest["policy"] != 1
            or type(manifest.get("schemaVersion")) is not int or manifest["schemaVersion"] != 1
            or not isinstance(manifest.get("repository"), str)
            or manifest["repository"] not in {"https://github.com/keybase/client", "https://github.com/keybase/client.git"}
            or manifest.get("goOS") != "darwin" or not isinstance(manifest.get("goArch"), str)
            or manifest["goArch"] not in {"arm64", "amd64"}):
        raise ValueError("Bundled backend build record has an unsupported shape or policy")
    for key, length in (("upstream", 40), ("binarySHA256", 64), ("patchSHA256", 64)):
        if not isinstance(manifest.get(key), str) or not re.fullmatch(r"[0-9a-f]{" + str(length) + "}", manifest[key]):
            raise ValueError("Bundled backend build record has an invalid hash")
    if manifest["binarySHA256"] != binary_hash:
        raise ValueError("Bundled backend hash does not match its build record")
    if (manifest["upstream"] != upstream or manifest["patchSHA256"] != patch_hash
            or manifest.get("officialGoVersion") != go_version):
        raise ValueError("Bundled backend provenance does not match this checkout")
    return manifest


# codesign reads its -R argument as a file path unless it begins with "=".
DEVELOPER_ID_REQUIREMENT = ('=anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists '
                            'and certificate leaf[field.1.2.840.113635.100.6.1.13] exists')


def check_release_signature(data: bytes) -> str:
    text = data.decode("utf-8", errors="strict")
    if ("Signature=adhoc" in text or not re.search(r"(?m)^Authority=Developer ID Application: .+$", text)
            or not re.search(r"(?m)^Timestamp=.+$", text) or not re.search(r"(?m)^CodeDirectory .*\bruntime\b", text)):
        raise ValueError("Release requires Developer ID, hardened runtime, and a secure timestamp")
    team = re.search(r"(?m)^TeamIdentifier=([A-Z0-9]{10})$", text)
    if not team:
        raise ValueError("Release signer has no valid team identity")
    return team[1]


def inspect(app: Path, *, release: bool = False) -> dict:
    if app.is_symlink() or not app.is_dir():
        raise ValueError("App must be a regular bundle directory")
    app = app.resolve(strict=True)
    info = plistlib.loads(bounded_read(app / "Contents/Info.plist", 64 * 1024))
    minimum = bounded_read(SCRIPTS.parent / ".macos-version", 64).decode("ascii").strip()
    version(minimum)
    if info.get("LSMinimumSystemVersion") != minimum or info.get("CFBundleExecutable") != "KeybaseMinimal":
        raise ValueError("App metadata disagrees with the supported deployment policy")
    report = {}
    teams = set()
    lock = json.loads(bounded_read(SCRIPTS.parent / "backend/upstream.json", 4096))
    manifest = check_manifest(bounded_read(app / "Contents/Resources/backend.json", 4096),
        bounded_hash(app / "Contents/Helpers/keybase-minimalist", 512 * 1024 * 1024),
        upstream=lock["commit"], patch_hash=bounded_hash(SCRIPTS.parent / "backend/patches/minimalist.patch", 16 * 1024 * 1024),
        go_version="go" + bounded_read(SCRIPTS.parent / ".go-version", 64).decode("ascii").strip())
    architecture_sets = {}
    with tempfile.TemporaryDirectory(prefix="keybase-package-inspection-") as temporary:
        environment = {"HOME": temporary, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "C", "LC_ALL": "C"}
        for name in ("Contents/MacOS/KeybaseMinimal", "Contents/Helpers/keybase-minimalist"):
            binary = app / name
            if binary.is_symlink() or not binary.is_file():
                raise ValueError("App executable must be a regular file")
            commands = surface.bounded_run(["/usr/bin/otool", "-arch", "all", "-l", str(binary)],
                environment=environment, label="Deployment metadata", timeout=15, output_limit=512 * 1024)
            archs = surface.bounded_run(["/usr/bin/lipo", "-archs", str(binary)],
                environment=environment, label="Architecture metadata", timeout=10, output_limit=1024)
            report[name] = check_deployment(commands, archs, minimum)
            architecture_sets[name] = parse_architectures(archs)
            if release:
                signature = surface.bounded_run(["/usr/bin/codesign", "-d", "--verbose=4", str(binary)],
                    environment=environment, label="Release signature", timeout=15, output_limit=32 * 1024,
                    include_stderr=True)
                teams.add(check_release_signature(signature))
                # Check Apple's certificate chain/OIDs as well as display metadata.
                surface.bounded_run(["/usr/bin/codesign", "--verify", "--strict", "-R", DEVELOPER_ID_REQUIREMENT, str(binary)],
                    environment=environment, label="Developer ID trust", timeout=30, output_limit=8192)
        backend_archs = architecture_sets["Contents/Helpers/keybase-minimalist"]
        check_architecture_compatibility(architecture_sets["Contents/MacOS/KeybaseMinimal"], backend_archs)
        if {"arm64": "arm64", "amd64": "x86_64"}[manifest["goArch"]] not in backend_archs:
            raise ValueError("Backend architecture disagrees with its build record")
        if release and len(teams) != 1:
            raise ValueError("App and backend must have the same Developer ID team")
        surface.bounded_run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)],
            environment=environment, label="App signature validation", timeout=30, output_limit=8192)
    return report


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--release", action="store_true")
    args = parser.parse_args()
    try:
        inspect(args.app, release=args.release)
        print("App package passed: signatures, backend provenance, native architectures, and macOS deployment target.")
        return 0
    except (OSError, ValueError, surface.SurfaceError) as error:
        parser.exit(1, f"App package check failed: {error}\n")


if __name__ == "__main__":
    raise SystemExit(main())
