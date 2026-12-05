#!/usr/bin/env python3
"""Reclaim Minga's generated caches without discarding recovered source or index data."""

import argparse
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import time


RECOVERED_CACHES = ("_build", "deps", ".expert/build", ".expert/indexes", "macos/DerivedData", "macos/.build", "zig/.zig-cache", "zig/zig-out", "tmp", ".minga-dev/profile/cache")
XCODE_PROCESSES = {"Xcode", "xcodebuild", "swiftc", "swift-frontend", "XCBBuildService"}
EXPERT_PROCESSES = {"expert", "beam.smp"}


def directory(root, relative):
    """Only descend through real directories, never symlinks."""
    for part in Path(relative).parts:
        root = root / part
        if root.is_symlink() or not root.is_dir():
            return None
    return root


def contains(root, path):
    return path == root or root in path.parents


def timestamp(path):
    info = path.lstat()
    return max(info.st_mtime, info.st_ctime)


def stale_tree(path, cutoff):
    if timestamp(path) > cutoff:
        return False
    for root, dirs, files in os.walk(path, followlinks=False):
        for name in dirs + files:
            if timestamp(Path(root) / name) > cutoff:
                return False
    return True


def nested_repository(path):
    for _, dirs, files in os.walk(path, followlinks=False):
        if ".git" in dirs or ".git" in files:
            return True
    return False


def remove_cache_directory(path):
    def onerror(_function, _name, error):
        # Another cleanup or a compiler may already have removed this entry.
        if not isinstance(error[1], FileNotFoundError):
            raise error[1]

    try:
        shutil.rmtree(path, onerror=onerror)
    except PermissionError:
        # Go module caches deliberately contain read-only directories. Change
        # permissions only on directories owned by this user inside the cache.
        for root, _, _ in os.walk(path, followlinks=False):
            info = os.lstat(root)
            if stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & stat.S_IWUSR:
                os.chmod(root, info.st_mode | stat.S_IWUSR)
        shutil.rmtree(path, onerror=onerror)


class Sweep:
    def __init__(self, args):
        self.args = args
        self.cutoff = time.time() - args.days * 86400
        self.count = 0
        self.failures = 0
        result = subprocess.run(["git", "-C", str(args.primary), "worktree", "list", "--porcelain"], check=True, capture_output=True, text=True)
        self.worktrees = [Path(line[9:]) for line in result.stdout.splitlines() if line.startswith("worktree ")]
        self.refresh_processes()

    def refresh_processes(self):
        result = subprocess.run(["ps", "-axo", "comm="], check=True, capture_output=True, text=True)
        self.processes = [Path(line.strip()) for line in result.stdout.splitlines() if line.strip()]
        self.names = {p.name for p in self.processes}

    def say(self, message):
        if not self.args.quiet:
            print(message, flush=True)

    def remove(self, path):
        if contains(path, self.args.current) or any(contains(path, root) for root in self.worktrees) or any(p.is_absolute() and contains(path, p) for p in self.processes):
            self.say(f"keep cache {path}: in use")
            return
        if self.args.dry_run:
            self.say(f"remove cache {path} (dry run)")
        else:
            try:
                remove_cache_directory(path)
            except OSError as error:
                self.failures += 1
                print(f"failed cache {path}: {error}", file=sys.stderr)
                return
            print(f"removed cache {path}", flush=True)
        self.count += 1

    def recovered(self):
        for recovery in sorted(self.args.common.glob("minga-prune-recovery.*")):
            if recovery.is_symlink() or not recovery.is_dir():
                continue
            checkout = directory(recovery, "checkout")
            gitdir = directory(recovery, "gitdir")
            if not checkout or not gitdir or not (gitdir / "index").is_file():
                continue
            self.trim_checkout(checkout, RECOVERED_CACHES, [f"--git-dir={gitdir}", f"--work-tree={checkout}"])

    def trim_checkout(self, checkout, relatives, git_options=()):
        paths = {relative: path for relative in relatives if (path := directory(checkout, relative))}
        if not paths:
            return
        result = subprocess.run(["git", *git_options, "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *paths], cwd=checkout, capture_output=True)
        if result.returncode:
            self.say(f"keep cache {checkout}: cannot verify index: {os.fsdecode(result.stderr).strip()}")
            return
        protected = [os.fsdecode(name) for name in result.stdout.split(b"\0") if name]
        for relative, path in paths.items():
            if any(name == relative or name.startswith(relative + "/") for name in protected):
                self.say(f"keep cache {path}: contains tracked or nonignored files")
            elif relative in {"tmp", "deps"} and nested_repository(path):
                self.say(f"keep cache {path}: contains another Git repository")
            else:
                self.remove(path)

    def orphaned(self):
        parent = self.args.primary.parent / "minga-worktrees"
        if parent.is_symlink() or not parent.is_dir():
            return
        for root in sorted(parent.iterdir()):
            if root.is_symlink() or not root.is_dir() or (root / ".git").exists() or (root / ".git").is_symlink():
                continue
            if contains(root, self.args.current) or any(contains(root, worktree) or contains(worktree, root) for worktree in self.worktrees):
                continue
            # Expert and dev-profile processes can recreate their folders after Git removes a worktree. Do not treat an arbitrary unregistered directory as disposable.
            if not {p.name for p in root.iterdir()} <= {".expert", ".minga-dev"}:
                continue
            for relative in (".expert/build", ".expert/indexes", ".minga-dev/profile/cache"):
                path = directory(root, relative)
                if path and stale_tree(path, self.cutoff):
                    self.remove(path)
            if not self.args.dry_run:
                for relative in (".expert", ".minga-dev/profile", ".minga-dev", "."):
                    try:
                        (root / relative).rmdir()
                    except OSError:
                        pass

    def xcode(self):
        self.refresh_processes()
        derived = Path.home() / "Library/Developer/Xcode/DerivedData"
        if not derived.is_dir() or derived.is_symlink():
            return
        # Missing workspaces are orphaned even while a different Xcode project
        # builds. Eviction of caches belonging to live workspaces needs idle tools.
        include_live = self.args.shared and not self.names & (XCODE_PROCESSES | EXPERT_PROCESSES)
        for path in sorted(derived.glob("Minga-*")):
            if not re.fullmatch(r"Minga-[a-z]{28}", path.name) or path.is_symlink() or not path.is_dir():
                continue
            if not include_live:
                if timestamp(path) > self.cutoff:
                    continue
                try:
                    with (path / "info.plist").open("rb") as info:
                        workspace = plistlib.load(info).get("WorkspacePath")
                except FileNotFoundError:
                    workspace = None
                except (OSError, ValueError, plistlib.InvalidFileException):
                    continue
                if workspace and (not isinstance(workspace, str) or Path(workspace).exists()):
                    continue
            self.remove(path)

    def shared(self):
        self.refresh_processes()
        cache_home = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
        if path := directory(cache_home, "minga/zig-local"):
            if "zig" in self.names:
                self.say(f"keep cache {path}: Zig is running")
            else:
                self.remove(path)
        expert_active = self.names & EXPERT_PROCESSES
        xcode_active = self.names & (XCODE_PROCESSES | EXPERT_PROCESSES)
        if expert_active:
            self.say(f"keep live Expert caches: active {', '.join(sorted(expert_active))}; stop Expert and Mix first")
        if xcode_active:
            self.say(f"keep live Xcode caches: active {', '.join(sorted(xcode_active))}")
        for root in self.worktrees:
            if not expert_active:
                self.trim_checkout(root, (".expert/build", ".expert/indexes"))
            if not xcode_active:
                self.trim_checkout(root, ("macos/DerivedData",))

    def run(self):
        self.recovered()
        self.orphaned()
        self.xcode()
        if self.args.shared:
            self.shared()
        self.say(f"{'Removable' if self.args.dry_run else 'Removed'} cache directories: {self.count}")
        return int(bool(self.failures))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--primary", type=Path, required=True)
    parser.add_argument("--common", type=Path, required=True)
    parser.add_argument("--current", type=Path, required=True)
    parser.add_argument("--days", type=int, required=True)
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--quiet", action="store_true")
    parser.add_argument("--shared", action="store_true")
    args = parser.parse_args()
    try:
        return Sweep(args).run()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        print(f"cache sweep failed: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
