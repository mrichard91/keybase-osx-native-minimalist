#!/usr/bin/env python3
"""Prevent source edits or branch switches from relabeling a release artifact."""
import argparse
import os
from pathlib import Path
import re
import subprocess


def check_source(root: Path, expected: str) -> None:
    if not re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})", expected):
        raise ValueError("Release requires a complete commit identity")
    # Git environment overrides can redirect -C to an unrelated repository or
    # index. Global configuration and fsmonitor/ignorestat must not hide changes.
    environment = {name: value for name, value in os.environ.items() if not name.startswith("GIT_")}
    environment.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
    command = ["/usr/bin/git", "-c", "core.fsmonitor=false", "-c", "core.ignorestat=false",
               "-c", "core.hooksPath=/dev/null", "-C", str(root)]
    actual_root = subprocess.check_output(command + ["rev-parse", "--show-toplevel"], env=environment, text=True).strip()
    if Path(actual_root).resolve() != root.resolve():
        raise ValueError("Release source is not the requested repository root")
    head = subprocess.check_output(command + ["rev-parse", "--verify", "HEAD"], env=environment, text=True).strip()
    entries = subprocess.check_output(command + ["ls-files", "-v", "-z"], env=environment)
    for entry in entries.split(b"\0"):
        if entry and (entry[:1].islower() or entry[:1] == b"S"):
            raise ValueError("Release source has assume-unchanged or skip-worktree index flags")
    status = subprocess.check_output(command + ["status", "--porcelain=v1", "--untracked-files=normal"], env=environment, text=True)
    if head != expected or status:
        raise ValueError("Release source changed; rebuild and validate the intended commit")
    # Status never lists ignored paths, yet SwiftPM compiles a stray source in an
    # ignored directory and Python prefers a cached module. Only the two
    # top-level build directories and Finder metadata may be ignored.
    ignored = subprocess.check_output(command + ["ls-files", "--others", "--ignored", "--exclude-standard", "-z",
                                                 "--", ".", ":(exclude)build", ":(exclude).build"], env=environment)
    for entry in ignored.split(b"\0"):
        # A nested checkout inside a build directory is listed despite the
        # pathspec exclusion, so the prefix is checked here as well.
        if entry and not entry.startswith((b"build/", b".build/")) and entry.rpartition(b"/")[2] != b".DS_Store":
            raise ValueError("Release source has ignored files outside the build directories")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--commit", required=True)
    args = parser.parse_args()
    try:
        check_source(args.root, args.commit)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Release source check failed: {error}\n")
