#!/usr/bin/env python3
"""Test launcher decisions at the boundary, without starting Mix or a GUI."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REPO = Path(__file__).resolve().parents[2]
FILE = "notes/draft with spaces.txt"
VERSION = "0.1.0-dev.7"
RECORDER = """#!/usr/bin/env python3
import base64, json, os, sys
args = sys.argv[1:]
if args == ['start']:
    args = [base64.urlsafe_b64decode(value + '=' * (-len(value) % 4)).decode()
            for value in os.environ['MINGA_CLI_ARGS_B64'].split(',') if value]
elif args[:2] == ['minga', '--']:
    args = args[2:]
backend = os.environ.get('MINGA_LAUNCH_BACKEND', 'tui')
if os.path.basename(sys.argv[0]) == 'minga-mac':
    backend = 'mac'
print(json.dumps([backend, args, os.environ.get('WAYLAND_DISPLAY'), os.environ.get('DISPLAY')]))
"""


class FrontendLauncherTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="minga launch test ")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.source = self.root / "source"
        self.release = self.root / "usr/lib/minga"
        self.bin = self.root / "usr/bin"
        self.home = self.root / "home"
        self.home.mkdir()
        for relative in ("bin/minga", "bin/minga-go", "bin/lib/minga", "bin/lib/source-cli.sh",
                         "bin/lib/frontend.sh", "bin/lib/erl-flags.sh", "scripts/dev_profile.py"):
            destination = self.source / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(REPO / relative, destination)
        self.put(self.source / "bin/lib/minga-mac", RECORDER, executable=True)
        self.put(self.bin / "mix", RECORDER, executable=True)
        self.put(self.release / "bin/minga", RECORDER, executable=True)
        self.put(self.release / "releases/start_erl.data", f"17.1.1 {VERSION}")
        launchers = self.release / "launchers"
        launchers.mkdir()
        shutil.copy2(REPO / "macos/Resources/bin/minga-tui", launchers / "minga")
        shutil.copy2(REPO / "bin/lib/frontend.sh", launchers / "frontend.sh")
        (self.bin / "minga").symlink_to("../lib/minga/launchers/minga")
        self.platform("Linux")
        self.commands = (self.source / "bin/minga", self.bin / "minga")
        self.env = {"HOME": str(self.home), "PATH": str(self.bin) + ":" + os.environ["PATH"],
                    "MINGA_SKIP_NATIVE_LAUNCH_BUILD": "1", "MINGA_DISABLE_LAUNCH_STDIO_REDIRECT": "1"}

    def put(self, path, content, executable=False):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content)
        if executable:
            path.chmod(0o755)

    def platform(self, os_name):
        self.put(self.bin / "uname", f"#!/bin/sh\necho {os_name}\n", executable=True)

    def install_renderer_file(self):
        for path in (self.source / "priv", self.release / f"lib/minga-{VERSION}/priv"):
            path.mkdir(parents=True)
            (path / "minga-renderer-gtk").symlink_to(shutil.which("true"))

    def run_launcher(self, launcher, *args, **env):
        return subprocess.run([launcher, *args], cwd=self.home, env={**self.env, **env},
                              text=True, capture_output=True, start_new_session=True, timeout=3)

    def check_launch(self, launcher, *args, backend, forwarded=None, **env):
        result = self.run_launcher(launcher, *args, **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [backend, list(args) if forwarded is None else forwarded,
                                                     env.get("WAYLAND_DISPLAY"), env.get("DISPLAY")])

    def test_graphical_default_preserves_path_and_display_environment(self):
        self.install_renderer_file()
        for command in self.commands:
            self.check_launch(command, FILE, backend="gtk", WAYLAND_DISPLAY="wayland-1")
            self.check_launch(command, "+gui", FILE, backend="gtk", forwarded=[FILE], DISPLAY=":2")

    def test_forced_terminal_and_no_display_do_not_choose_installed_gui(self):
        self.install_renderer_file()
        for command in self.commands:
            self.check_launch(command, "--tui", FILE, backend="tui", forwarded=[FILE],
                              DISPLAY=":2", MINGA_TTY="/dev/null")
            self.check_launch(command, FILE, backend="tui", MINGA_TTY="/dev/null")
        self.check_launch(self.source / "bin/minga-go", FILE, backend="tui",
                          DISPLAY=":2", MINGA_TTY="/dev/null")

    def test_terminal_only_install_falls_back_only_when_a_terminal_is_available(self):
        for command in self.commands:
            self.check_launch(command, FILE, backend="tui", DISPLAY=":2", MINGA_TTY="/dev/null")
            failure = self.run_launcher(command, FILE, DISPLAY=":2")
            self.assertNotEqual(failure.returncode, 0)
            self.assertIn("no terminal available", failure.stderr)
            failure = self.run_launcher(command, "+gui", FILE, DISPLAY=":2", MINGA_TTY="/dev/null")
            self.assertNotEqual(failure.returncode, 0)
            self.assertIn("GTK4 renderer not installed", failure.stderr)

    def test_explicit_gui_needs_a_display_and_cli_bypasses_gui_checks(self):
        for command in self.commands:
            result = self.run_launcher(command, "+gui", FILE, MINGA_TTY="/dev/null")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("requires a Wayland or X11 display", result.stderr)
            for args in (("--version",), ("--help",), ("--headless",),
                         ("sessions", "ssh://example.test")):
                self.check_launch(command, "+gui", *args, backend="tui", forwarded=list(args))

    def test_mac_default_delegates_to_native_launcher_not_mix_tui(self):
        self.platform("Darwin")
        bundled = self.home / "Applications/Minga.app/Contents/Resources/bin/minga"
        self.put(bundled, RECORDER.replace("== 'minga-mac'", "== 'minga'"), executable=True)
        for command in self.commands:
            self.check_launch(command, FILE, backend="mac")
            self.check_launch(command, "--tui", FILE, backend="tui", forwarded=[FILE])


if __name__ == "__main__":
    unittest.main()
