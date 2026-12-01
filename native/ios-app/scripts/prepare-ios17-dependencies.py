#!/usr/bin/env python3
"""Prepare ONLY Poki's pinned PiSwift for an opt-in iOS 17 build.

Run from any directory: python3 native/ios-app/scripts/prepare-ios17-dependencies.py
Use build/ios17-deps/PiSwift as the local PiSwift package. Requires Swift 6.2
for building, not for this preparation step. Never resets an existing checkout.
"""

from pathlib import Path
import os
import re
import subprocess
import sys

REVISION = "13f157d78ec2eb1ed95d5623518ec92f8aaf7ef0"
UPSTREAM_URL = "https://github.com/xibbon/PiSwift.git"
CHECKOUT = Path("build/ios17-deps/PiSwift")
HELPER = Path("native/ios-app/compat/PokiLegacyMutex.swift")
# project-base.yml products: PiSwiftAgent, PiSwiftAI, PiSwiftMCP, plus their
# transitive local targets. No Chord/Durable/Codemode product is built by Poki.
BUILD_TARGETS = ("PiSwiftAgent", "PiSwiftAI", "PiSwiftMCP",
                 "PiSwiftSchema", "PiSwiftTelemetry")
MUTEX_FILES = (
    "Sources/PiSwiftAI/AnthropicMessageThreads.swift",
    "Sources/PiSwiftAI/LockedState.swift",
    "Sources/PiSwiftAI/ToolValidation.swift",
    "Sources/PiSwiftSchema/Annotations.swift",
    "Sources/PiSwiftSchema/Checks.swift",
    "Sources/PiSwiftSchema/Compiler.swift",
    "Sources/PiSwiftSchema/DepthSafety.swift",
    "Sources/PiSwiftSchema/Shared.swift",
    "Sources/PiSwiftSchema/Validator.swift",
)
HELPER_FILES = tuple(f"Sources/{target}/PokiLegacyMutex.swift"
                     for target in ("PiSwiftAI", "PiSwiftSchema"))
MUTEX = re.compile(r"\bMutex\b")
SYNC = re.compile(r"\bSynchronization\b")


def git(directory, *args):
    # Never relay git output on failure: credential helpers / URL rewrites may
    # put private information in diagnostics, even for this public remote.
    result = subprocess.run(
        ["git", "-c", "core.hooksPath=/dev/null", "-C", str(directory), *args],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        env={**os.environ, "GIT_TERMINAL_PROMPT": "0"}, check=False,
    )
    if result.returncode:
        raise RuntimeError(f"git {args[0]} failed (exit {result.returncode}); output suppressed")
    return result.stdout


def patched_source(relative, original):
    text = original.decode("utf-8")
    if relative == "Package.swift":
        old = "platforms: [.macOS(.v15), .iOS(.v18)],"
        if text.count(old) != 1:
            raise RuntimeError("Pinned PiSwift manifest did not match the audited platform declaration")
        return text.replace(old, old.replace(".iOS(.v18)", ".iOS(.v17)"), 1).encode()
    if text.count("import Synchronization\n") != 1 or not MUTEX.search(text):
        raise RuntimeError(f"Pinned Mutex source did not match audit: {relative}")
    replacement = "" if "import Foundation\n" in text else "import Foundation\n"
    text = text.replace("import Synchronization\n", replacement, 1)
    text = MUTEX.sub("PokiLegacyMutex", text)
    if SYNC.search(text):
        raise RuntimeError(f"Unaudited Synchronization API: {relative}")
    return text.encode()


def validate_and_plan(checkout, helper):
    """Validate the entire checkout before writing; accept original OR exact patch."""
    if git(checkout, "rev-parse", "HEAD").decode().strip() != REVISION:
        raise RuntimeError("PiSwift HEAD is not the pinned revision; refusing to change it")
    if Path(git(checkout, "rev-parse", "--show-toplevel").decode().strip()).resolve() != checkout.resolve():
        raise RuntimeError("PiSwift destination is not its own git checkout")
    if git(checkout, "diff", "--cached", "--name-only"):
        raise RuntimeError("PiSwift has staged changes; refusing to overwrite them")

    allowed = {"Package.swift", *MUTEX_FILES, *HELPER_FILES}
    for entry in git(checkout, "status", "--porcelain=v1", "-z", "--untracked-files=all").split(b"\0"):
        if entry and (entry[:3] not in (b" M ", b"?? ") or
                      entry[3:].decode("utf-8") not in allowed):
            raise RuntimeError("PiSwift contains unexpected local changes; no files were patched")

    # Audit the full build closure, not only files already in the replacement list.
    actual = set()
    for target in BUILD_TARGETS:
        directory = checkout / "Sources" / target
        if not directory.is_dir():
            raise RuntimeError(f"Missing audited PiSwift target: {target}")
        for source in directory.rglob("*.swift"):
            relative = source.relative_to(checkout).as_posix()
            if relative in HELPER_FILES:
                continue
            text = source.read_text()
            if SYNC.search(text) or MUTEX.search(text) or "PokiLegacyMutex" in text:
                actual.add(relative)
    if actual != set(MUTEX_FILES):
        raise RuntimeError("PiSwift Mutex file inventory differs from the audited build closure")

    plan = []
    for relative in ("Package.swift", *MUTEX_FILES):
        path = checkout / relative
        if path.is_symlink() or not path.is_file():
            raise RuntimeError(f"Expected regular PiSwift source: {relative}")
        original = git(checkout, "show", f"{REVISION}:{relative}")
        patched = patched_source(relative, original)
        current = path.read_bytes()
        if current not in (original, patched):
            raise RuntimeError(f"PiSwift file is neither original nor this exact patch: {relative}")
        if current != patched:
            plan.append((path, patched))
    for relative in HELPER_FILES:
        path = checkout / relative
        if path.is_symlink() or (path.exists() and path.read_bytes() != helper):
            raise RuntimeError(f"PiSwift compatibility helper differs from this patch: {relative}")
        if not path.exists():
            plan.append((path, helper))
    return plan


def prepare(repo_root):
    checkout = repo_root / CHECKOUT
    helper = (repo_root / HELPER).read_bytes()
    if checkout.is_symlink():
        raise RuntimeError("PiSwift checkout must not be a symlink")
    if not checkout.exists():
        checkout.mkdir(parents=True)
        git(checkout, "init", "--quiet")
        git(checkout, "fetch", "--quiet", "--no-tags", "--depth=1", UPSTREAM_URL, REVISION)
        # Only this dedicated, newly-created build checkout is checked out.
        # The Poki working tree / branch is never checked out, staged or reset.
        git(checkout, "checkout", "--quiet", "--detach", REVISION)
    if not (checkout / ".git").is_dir():
        raise RuntimeError("Existing PiSwift directory is not a standalone git checkout")
    plan = validate_and_plan(checkout, helper)
    for path, content in plan:
        path.write_bytes(content)
    # Full read-back also makes interrupted partial patch applications resumable.
    if validate_and_plan(checkout, helper):
        raise RuntimeError("PiSwift patch verification failed")
    return checkout, len(plan)


def main():
    try:
        checkout, count = prepare(Path(__file__).resolve().parents[3])
    except (OSError, UnicodeError, RuntimeError):
        # Do not print raw exception strings: OS/git errors may contain private paths
        # or credential-bearing URLs supplied by the surrounding environment.
        print("PiSwift iOS 17 preparation failed: pinned checkout or patch validation failed. "
              "Inspect the dedicated build/ios17-deps/PiSwift checkout; no reset is performed.", file=sys.stderr)
        return 1
    print(f"PiSwift {REVISION}: iOS 17 patch verified ({count} files written).")
    print(f"Local package: {checkout}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
