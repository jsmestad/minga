"""Exercise cleanup and recovery in disposable Git repositories, without GitHub or waiting for real time to pass."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "scripts/prune_worktrees"


class PruneWorktreesTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.repo = self.root / "repo"
        self.repo.mkdir()
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        self.prs = self.root / "pull-requests"
        self.prs.touch()
        gh = bin_dir / "gh"
        gh.write_text('''#!/usr/bin/env bash
if [[ "$1 $2" == 'auth status' ]]; then exit 0; fi
if [[ "$1 $2" != 'pr list' ]]; then exit 1; fi
while [[ $# -gt 0 ]]; do
  if [[ $1 == --head ]]; then
    awk -F '\\t' -v b="$2" '$1 == b { print $2 "\\t" $3 "\\t" $4 }' "$PRUNE_TEST_PRS"
    exit
  fi
  shift
done
cat "$PRUNE_TEST_PRS"
''')
        gh.chmod(0o755)
        date = bin_dir / "date"
        date.write_text('''#!/usr/bin/env bash
if [[ $# == 1 && $1 == '+%s' && -n ${PRUNE_TEST_NOW:-} ]]; then
  printf '%s\\n' "$PRUNE_TEST_NOW"
else
  exec "$PRUNE_TEST_REAL_DATE" "$@"
fi
''')
        date.chmod(0o755)
        self.env = dict(os.environ, PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", PRUNE_TEST_PRS=str(self.prs), PRUNE_TEST_REAL_DATE=shutil.which("date"), GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        self.git("init", "-q", "--template=", "--initial-branch=main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.com")
        for file in ("staged.txt", "staged-delete.txt", "renamed.txt", "deleted/file.txt", "type-change.txt"):
            path = self.repo / file
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("original\n")
        self.git("add", ".")
        self.git("commit", "-qm", "initial")
        self.base = self.git("rev-parse", "HEAD").strip()

    def git(self, *args, cwd=None):
        result = subprocess.run(["git", *args], cwd=cwd or self.repo, env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def worktree(self, name, detached=False, path=None):
        path = path or self.root / name
        args = ["--detach"] if detached else ["-b", name]
        self.git("worktree", "add", "-q", *args, str(path), self.base)
        return path

    def prune(self, *args, old=False):
        env = self.env.copy()
        if old:
            env["PRUNE_TEST_NOW"] = str(int(time.time()) + 2 * 86400)
        result = subprocess.run(["bash", str(SCRIPT), *args], cwd=self.repo, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def recovery(self):
        (recovery,) = (self.repo / ".git").glob("minga-prune-recovery.*")
        return recovery

    def test_staged_deleted_renamed_and_symlink_changes_without_pr(self):
        dirty = self.worktree("dirty")
        (dirty / "staged.txt").write_text("staged version\n")
        self.git("add", "staged.txt", cwd=dirty)
        (dirty / "staged.txt").write_text("unstaged version\n")
        self.git("mv", "renamed.txt", "renamed-dest.txt", cwd=dirty)
        self.git("rm", "staged-delete.txt", cwd=dirty)
        shutil.rmtree(dirty / "deleted")
        (dirty / "new-link").symlink_to("missing-target")
        (dirty / "type-change.txt").unlink()
        (dirty / "type-change.txt").symlink_to("staged.txt")
        self.assertIn("keep    dirty:", self.prune())
        recent = self.prune("--stale-days", "1")
        self.assertIn("keep    dirty: no PR for branch dirty; latest activity was", recent)
        self.assertIn("less than 1 days ago", recent)
        self.assertIn("candidate dirty:", self.prune("--stale-days", "1", old=True))
        self.assertTrue(dirty.exists())
        self.assertIn("removed dirty:", self.prune("--stale-days", "1", "--yes", old=True))
        self.assertFalse(dirty.exists())
        recovered = self.recovery()
        self.assertEqual((recovered / "checkout/staged.txt").read_text(), "unstaged version\n")
        self.assertTrue((recovered / "checkout/new-link").is_symlink())
        self.assertTrue((recovered / "checkout/type-change.txt").is_symlink())
        self.assertFalse((recovered / "checkout/deleted").exists())
        self.assertEqual(self.git(f"--git-dir={recovered / 'gitdir'}", "show", ":staged.txt"), "staged version\n")
        self.assertEqual(self.git(f"--git-dir={recovered / 'gitdir'}", "show", ":renamed-dest.txt"), "original\n")
        self.assertEqual(self.git("rev-parse", "refs/heads/dirty").strip(), self.base)

    def test_detached_head_is_recoverable_even_without_its_reflog(self):
        detached = self.worktree("detached", detached=True)
        self.git("commit", "-qm", "detached only", "--allow-empty", cwd=detached)
        head = self.git("rev-parse", "HEAD", cwd=detached).strip()
        gitdir = Path(self.git("rev-parse", "--absolute-git-dir", cwd=detached).strip())
        (gitdir / "logs/HEAD").unlink()
        self.assertIn("keep    detached: detached HEAD", self.prune())
        recent = self.prune("--stale-days", "1")
        self.assertIn("keep    detached: detached HEAD", recent)
        self.assertIn("less than 1 days ago", recent)
        self.assertIn("candidate detached:", self.prune("--stale-days", "1", old=True))
        self.assertIn("removed detached:", self.prune("--stale-days", "1", "--yes", old=True))
        self.assertFalse(detached.exists())
        recovered = self.recovery()
        ref = f"refs/minga-prune-recovery/{recovered.name}"
        self.assertEqual(self.git("rev-parse", f"{ref}^").strip(), head)
        self.assertEqual(self.git(f"--git-dir={recovered / 'gitdir'}", "rev-parse", "HEAD").strip(), head)

    def test_nested_worktrees_are_recovered_separately(self):
        parent = self.worktree("parent")
        child = self.worktree("child", detached=True, path=parent / "child")
        self.git("worktree", "lock", str(child))
        result = self.prune("--stale-days", "1", "--yes", old=True)
        self.assertIn("keep    parent: contains registered worktree", result)
        self.assertIn("keep    child: worktree is locked", result)
        self.assertTrue(child.exists())
        self.git("worktree", "unlock", str(child))
        result = self.prune("--stale-days", "1", "--yes", old=True)
        self.assertIn("removed child:", result)
        self.assertTrue(parent.exists())
        self.assertFalse(child.exists())
        self.assertIn("removed parent:", self.prune("--stale-days", "1", "--yes", old=True))
        self.assertFalse(parent.exists())

    def test_finished_prs_use_same_stale_policy(self):
        attached = self.worktree("open")
        detached = self.worktree("open-detached", detached=True)
        clean = self.worktree("merged")
        dirty = self.worktree("merged-dirty")
        staged = self.worktree("merged-staged")
        closed = self.worktree("closed-dirty")
        unpublished = self.worktree("merged-unpublished")
        (dirty / "staged.txt").write_text("unstaged\n")
        (staged / "staged.txt").write_text("staged\n")
        self.git("add", "staged.txt", cwd=staged)
        self.git("commit", "-qm", "after closed PR", "--allow-empty", cwd=closed)
        (closed / "staged-delete.txt").unlink()
        self.git("commit", "-qm", "after merged PR", "--allow-empty", cwd=unpublished)
        unpublished_head = self.git("rev-parse", "HEAD", cwd=unpublished).strip()
        self.prs.write_text(f"open\tOPEN\t{self.base}\t42\nmerged\tMERGED\t{self.base}\t43\nmerged-dirty\tMERGED\t{self.base}\t44\nmerged-staged\tMERGED\t{self.base}\t45\nclosed-dirty\tCLOSED\t{self.base}\t46\nmerged-unpublished\tMERGED\t{self.base}\t47\n")

        default = self.prune("--yes")
        self.assertIn("removed merged: PR #43 MERGED", default)
        self.assertFalse(clean.exists())
        self.assertIn("origin refs are unavailable", default)
        self.git("update-ref", "refs/remotes/origin/main", self.base)
        recent = self.prune("--stale-days", "1", "--yes")
        for path in (dirty, staged, closed, unpublished):
            self.assertIn(f"keep    {path.name}: PR #", recent)
            self.assertTrue(path.exists())
        self.assertIn("less than 1 days ago", recent)
        self.assertIn("1 commits not on origin/main", recent)

        result = self.prune("--stale-days", "1", "--yes", old=True)
        self.assertIn("keep    open: PR #42 is open", result)
        self.assertIn("keep    open-detached: PR #42 is open", result)
        self.assertTrue(attached.exists())
        self.assertTrue(detached.exists())
        for path in (dirty, staged, closed, unpublished):
            self.assertIn(f"removed {path.name}: PR #", result)
            self.assertFalse(path.exists())
        self.assertEqual(len(list((self.repo / ".git").glob("minga-prune-recovery.*"))), 4)
        self.assertEqual(self.git("rev-parse", "refs/heads/merged-unpublished").strip(), unpublished_head)


if __name__ == "__main__":
    unittest.main()
