import importlib.machinery
import importlib.util
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "minga-drive"


def load_drive():
    loader = importlib.machinery.SourceFileLoader("minga_drive", str(SCRIPT))
    spec = importlib.util.spec_from_loader("minga_drive", loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


drive = load_drive()


def git(*args, cwd):
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True)


class CheckoutResolutionTest(unittest.TestCase):
    """`launch`'s checkout names one worktree of the server's repository, by path, branch or ticket number."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        base = Path(cls.tmp.name).resolve()
        cls.main = base / "repo"
        cls.main.mkdir()
        git("init", "-q", "-b", "main", cwd=cls.main)
        git("-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "--no-verify", "-q", "--allow-empty", "-m", "start", cwd=cls.main)
        trees = base / "trees"
        cls.trees = {}
        for folder, branch in [
            ("feat-drive-checkout-4741", "feat/drive-checkout-4741"),
            ("feat-ticket-47410", "feat/ticket-47410"),
            ("fix-folder-only-12", "fix/renamed-branch"),
            ("feat-one-99", "feat/one-99"),
            ("fix-two-99", "fix/two-99"),
        ]:
            git("worktree", "add", "-q", "-b", branch, str(trees / folder), cwd=cls.main)
            cls.trees[folder] = trees / folder
        git("worktree", "add", "-q", "--detach", str(trees / "detached"), cwd=cls.main)
        cls.trees["detached"] = trees / "detached"
        # A worktree whose folder is gone is not a candidate.
        git("worktree", "add", "-q", "-b", "gone-555", str(trees / "gone-555"), cwd=cls.main)
        subprocess.run(["rm", "-rf", str(trees / "gone-555")], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def resolve(self, spec):
        return drive.resolve_checkout(spec, self.main)

    def test_no_checkout_is_the_servers_own(self):
        self.assertEqual(self.resolve(None), self.main)

    def test_a_path_inside_a_worktree_names_that_worktree(self):
        tree = self.trees["fix-two-99"]
        self.assertEqual(self.resolve(str(tree / "lib" / "deep" / "file.ex")), tree)
        self.assertEqual(self.resolve(str(tree)), tree)
        self.assertEqual(self.resolve(str(self.main / "scripts")), self.main)

    def test_a_branch_name_names_its_worktree(self):
        self.assertEqual(self.resolve("feat/one-99"), self.trees["feat-one-99"])
        self.assertEqual(self.resolve("main"), self.main)

    def test_a_ticket_number_matches_a_whole_number_in_the_branch_or_folder(self):
        self.assertEqual(self.resolve("4741"), self.trees["feat-drive-checkout-4741"])
        self.assertEqual(self.resolve("#4741"), self.trees["feat-drive-checkout-4741"])
        self.assertEqual(self.resolve("47410"), self.trees["feat-ticket-47410"])
        self.assertEqual(self.resolve("12"), self.trees["fix-folder-only-12"])

    def test_more_than_one_match_is_an_error_listing_the_matches(self):
        with self.assertRaises(drive.ScriptError) as raised:
            self.resolve("99")
        message = str(raised.exception)
        self.assertIn("matches 2 worktrees", message)
        self.assertIn(str(self.trees["feat-one-99"]), message)
        self.assertIn(str(self.trees["fix-two-99"]), message)
        self.assertNotIn(str(self.trees["feat-drive-checkout-4741"]), message)

    def test_no_match_is_an_error_listing_every_worktree(self):
        for spec in ("feat/missing", "31337", "555", "/nowhere/near/a/worktree"):
            with self.subTest(spec=spec), self.assertRaises(drive.ScriptError) as raised:
                self.resolve(spec)
            message = str(raised.exception)
            self.assertIn("matches no worktree", message)
            self.assertIn(f"{self.main} (main)", message)
            self.assertIn(f"{self.trees['detached']} (detached HEAD)", message)
            self.assertNotIn("gone-555", message)

    def test_an_empty_checkout_is_an_error(self):
        for spec in ("", "  ", 4741):
            with self.subTest(spec=spec), self.assertRaises(drive.ScriptError):
                self.resolve(spec)


class CheckoutLaunchTest(unittest.TestCase):
    """An instance builds and runs from its own checkout."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.base = Path(tmp.name).resolve()

    def checkout(self, name, built):
        root = self.base / name
        (root / "bin" / "lib").mkdir(parents=True)
        if built:
            binary = drive.app_path(root) / "Contents" / "MacOS" / "Minga"
            binary.parent.mkdir(parents=True)
            binary.write_text("")
        return root

    def test_without_a_built_app_launch_says_how_to_build_it(self):
        root = self.checkout("unbuilt", built=False)
        server = drive.McpServer(self.base / "out", 5, build_first=False)
        self.addCleanup(server.shutdown)
        original = drive.resolve_checkout
        drive.resolve_checkout = lambda spec: root
        self.addCleanup(setattr, drive, "resolve_checkout", original)
        result = server.call_tool({"name": "launch", "arguments": {"checkout": "unbuilt"}})
        self.assertTrue(result["isError"])
        text = result["content"][0]["text"]
        self.assertIn(str(drive.app_path(root)), text)
        self.assertIn(f"cd {root} && mix protocol.gen && ", text)
        self.assertIn("mix swift.build", text)

    def recording_builds(self):
        """Replaces the build with one that records each root it builds and the most builds of one root that ran at once."""
        builds, running, most = [], {}, {}
        guard = threading.Lock()
        barrier = threading.Event()

        def fake_build(root):
            with guard:
                running[root] = running.get(root, 0) + 1
                most[root] = max(most.get(root, 0), running[root])
            # Hold the build open briefly so a second build of the same root, if the lock let it in, would overlap.
            barrier.wait(0.05)
            with guard:
                running[root] -= 1
                builds.append(root)

        original = drive.build
        drive.build = fake_build
        self.addCleanup(setattr, drive, "build", original)
        return builds, most

    def test_a_second_launch_of_a_checkout_builds_it_again(self):
        root = self.checkout("edited", built=True)
        builds, _ = self.recording_builds()
        server = drive.McpServer(self.base / "out", 5, build_first=True)
        self.addCleanup(server.shutdown)
        server.ensure_built(root)
        server.ensure_built(root)
        self.assertEqual(builds, [root, root])

    def test_racing_launches_of_one_checkout_build_one_after_the_other(self):
        first, second = self.checkout("first", built=True), self.checkout("second", built=True)
        builds, most = self.recording_builds()
        server = drive.McpServer(self.base / "out", 5, build_first=True)
        self.addCleanup(server.shutdown)
        threads = [threading.Thread(target=server.ensure_built, args=(root,)) for root in (first, first, second, first)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(sorted(builds), sorted([first, first, second, first]))
        self.assertEqual(most, {first: 1, second: 1})

    def test_the_instance_runs_its_checkouts_launcher_and_copies_from_it(self):
        root = self.checkout("other", built=True)
        (root / "fixture.txt").write_text("from the other checkout")
        record = self.base / "launched"
        launcher = root / "bin" / "lib" / "minga-mac"
        launcher.write_text(f"#!{sys.executable}\nimport pathlib, sys\npathlib.Path({str(record)!r}).write_text(sys.argv[0])\nsys.exit(3)\n")
        launcher.chmod(0o700)
        driven = drive.Driven(self.base / "workspace", self.base / "out", 10, root)
        with self.assertRaisesRegex(RuntimeError, "exited with status 3"):
            driven.start({"copy": {"mix.exs": "fixture.txt"}})
        driven.process.wait()
        self.assertEqual(record.read_text(), str(launcher))
        self.assertEqual((driven.project / "mix.exs").read_text(), "from the other checkout")
        driven.stop(force=True)


class DragToolTest(unittest.TestCase):
    """The drag tool sends one drag action with the fields an agent gave, then waits for the editor to settle (#4742)."""

    class Recorder:
        def __init__(self):
            self.requests = []

        def send(self, request, timeout=None):
            self.requests.append(request)
            return {"ok": True, "action": request["action"]}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.server = drive.McpServer(Path(tmp.name) / "out", 5, build_first=False)
        # The recorder is no real instance to stop, so only the server's own folder needs removing.
        self.addCleanup(drive.shutil.rmtree, self.server.workspace, True)
        self.recorder = self.Recorder()
        self.server.instances["1"] = self.recorder

    def test_drag_is_listed_and_forwards_its_ends_and_options(self):
        self.assertIn("drag", [tool["name"] for tool in drive.mcp_tools()])
        result = self.server.call_tool({"name": "drag", "arguments": {
            "instance": "1", "from": {"target": "editor/divider:vertical"}, "by": {"dx": -200}, "modifiers": ["shift"], "steps": 4,
        }})
        self.assertFalse(result["isError"])
        self.assertEqual(self.recorder.requests, [
            {"action": "drag", "from": {"target": "editor/divider:vertical"}, "by": {"dx": -200}, "modifiers": ["shift"], "steps": 4},
            {"action": "waitFrame"},
        ])

    def test_drag_without_settle_sends_only_the_drag(self):
        self.server.call_tool({"name": "drag", "arguments": {
            "instance": "1", "from": {"x": 10, "y": 20}, "to": {"row": 2, "col": 3}, "settle": False,
        }})
        self.assertEqual(self.recorder.requests, [{"action": "drag", "from": {"x": 10, "y": 20}, "to": {"row": 2, "col": 3}}])


class ExitedAssertionTest(unittest.TestCase):
    """The script assertion that the app quit by itself waits on the app's process."""

    def reap_instance(self, instance):
        instance.driven.process.wait()

    def driven_running(self, command):
        driven = drive.Driven(tempfile.mkdtemp(), tempfile.mkdtemp(), timeout=0.5)
        driven.process = subprocess.Popen(command)
        self.addCleanup(self.reap, driven.process)
        return driven

    def reap(self, process):
        if process.poll() is None:
            process.kill()
        process.wait()

    def test_an_app_that_quit_holds(self):
        self.assertIsNone(self.driven_running([sys.executable, "-c", "pass"]).exited())

    def test_an_app_still_running_fails_naming_the_wait(self):
        driven = self.driven_running([sys.executable, "-c", "import time; time.sleep(60)"])
        self.assertEqual(driven.exited(), "the app is still running 0 s later")

    def test_an_app_that_failed_names_its_status(self):
        self.assertEqual(self.driven_running([sys.executable, "-c", "raise SystemExit(3)"]).exited(), "the app exited with status 3")

    def test_the_runner_checks_exited_without_a_capture(self):
        instance = drive.Instance(1, "quit", [(1, {"action": "launch"}), (2, {"action": "assert", "that": "exited"})], Path(tempfile.mkdtemp()), Path(tempfile.mkdtemp()), 0.5)
        instance.driven.start = lambda launch: None
        instance.driven.process = subprocess.Popen([sys.executable, "-c", "pass"])
        self.addCleanup(self.reap_instance, instance)
        instance._run()
        self.assertEqual((instance.failures, instance.passed), ([], 1))


if __name__ == "__main__":
    unittest.main()
