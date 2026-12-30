#!/usr/bin/env python3
"""Capture fixed app provenance without consulting Git from the running app."""
from __future__ import annotations

import importlib.util
import json
import os
from pathlib import Path
import re
import stat

SCRIPTS = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("build_info_surface", SCRIPTS / "check-backend-surface.py")
surface = importlib.util.module_from_spec(spec)
spec.loader.exec_module(surface)

REVISION_KEY = "KeybaseMinimalSourceRevision"
STATE_KEY = "KeybaseMinimalSourceState"


def unavailable() -> dict[str, str]:
    return {STATE_KEY: "unavailable"}


def validate(info: object) -> dict[str, str]:
    if not isinstance(info, dict):
        raise ValueError("Invalid app build metadata")
    if info == unavailable():
        return unavailable()
    if (set(info) != {REVISION_KEY, STATE_KEY}
            or info.get(STATE_KEY) not in ("clean", "modified")
            or not isinstance(info.get(REVISION_KEY), str)
            or not re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", info[REVISION_KEY])):
        raise ValueError("Invalid app build metadata")
    return dict(info)


def capture(project: Path) -> dict[str, str]:
    # An archive extracted inside some other checkout must not inherit its HEAD.
    marker = project / ".git"
    if not marker.exists() or marker.is_symlink():
        return unavailable()
    environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    environment.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null", GIT_OPTIONAL_LOCKS="0")
    command = ["/usr/bin/git", "-c", "core.fsmonitor=false", "-c", "core.ignorestat=false",
               "-c", "core.hooksPath=/dev/null", "-C", str(project)]

    def git(*arguments: str) -> bytes:
        return surface.bounded_run(command + list(arguments), environment=environment,
            label="App source identification", timeout=15, output_limit=8 * 1024 * 1024)

    try:
        root = git("rev-parse", "--show-toplevel").decode("utf-8").strip()
        if Path(root).resolve() != project.resolve():
            return unavailable()
        revision = git("rev-parse", "--verify", "HEAD").decode("ascii").strip()
        entries = git("ls-files", "-v", "-z").split(b"\0")
        # These index flags can hide changed files from status. Never label such
        # a checkout clean, even if the flagged files happen to be unchanged.
        hidden = any(entry and (entry[:1].islower() or entry[:1] == b"S") for entry in entries)
        status = git("status", "--porcelain=v1", "-z", "--untracked-files=normal", "--ignore-submodules=none")
        if git("rev-parse", "--verify", "HEAD").decode("ascii").strip() != revision:
            return unavailable()
        return validate({REVISION_KEY: revision, STATE_KEY: "modified" if hidden or status else "clean"})
    except (OSError, ValueError, surface.SurfaceError):
        # No commit, no Git installation, or unreadable metadata is not a clean
        # source claim. Source archives remain buildable with an honest label.
        return unavailable()


def load(path: Path) -> dict[str, str]:
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as stream:
        metadata = os.fstat(stream.fileno())
        if not stat.S_ISREG(metadata.st_mode) or metadata.st_size > 4096:
            raise ValueError("App build metadata must be a bounded regular file")
        data = stream.read(4097)
    if len(data) > 4096:
        raise ValueError("App build metadata exceeds its size limit")
    return validate(json.loads(data))


def finish(project: Path, captured: dict[str, str]) -> dict[str, str]:
    captured = validate(captured)
    if captured[STATE_KEY] == "unavailable":
        return captured
    current = capture(project)
    if current.get(REVISION_KEY) != captured[REVISION_KEY]:
        raise ValueError("Source revision changed or became unavailable during compilation; rebuild the app")
    return {REVISION_KEY: captured[REVISION_KEY],
            STATE_KEY: "modified" if "modified" in (captured[STATE_KEY], current[STATE_KEY]) else "clean"}


if __name__ == "__main__":
    print(json.dumps(capture(SCRIPTS.parent), sort_keys=True))
