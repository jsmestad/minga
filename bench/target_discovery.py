#!/usr/bin/env python3
"""Run blinded Claude Code trials against a built checkout's real minga-drive MCP server.

Build each checkout first using minga-drive's build steps. Run `python3 bench/target_discovery.py --out DIR`. Pass `--checkout` for a different build and `--baseline DIR` to require the baseline's exact evaluator, fixtures and agent settings. Use `--holdout` only after selecting a winner.
"""

import argparse
import concurrent.futures
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "test" / "drive"
MODEL = "claude-haiku-4-5-20251001"
TRIALS = 5
BUDGET = 8
SYSTEM = "Use only the provided MCP tools, with a budget of eight calls including failures. For input, use named targets returned by the tools in this session, not coordinates or keys."
AGENT_FLAGS = ["-p", "--model", MODEL, "--effort", "low", "--restricted", "--setting-sources", "", "--strict-mcp-config", "--disable-slash-commands", "--tools", "", "--no-session-persistence", "--system-prompt", SYSTEM, "--output-format", "stream-json", "--verbose"]
# Screenshots and the full accessibility tree are local verification artifacts, never model input.
TOOLS = {"list_instances", "list_targets", "click", "hover", "scroll", "drag"}
POINTER = {"click", "hover", "scroll", "drag"}
COORDINATES = {"x", "y", "row", "col"}
NATIVE_CONTROLS = {"sheet/button:Cancel", "sheet/button:Open", "sheet/field:Search"}
NATIVE_LIST_WARNING = "The open sheet is blocking editor targets but exposes no reachable named controls."
EXPECTED_INPUT = {"file_tree": ("click", "filetree", "row"), "open_sheet": ("click", "sheet", "button"), "divider": ("drag", "editor", "divider"), "holdout": ("click", "minibuffer", "item")}
CASES = {
    "file_tree": ("open_by_target_name", 2, "Open lib/ledger/report.ex from the file tree."),
    "open_sheet": ("open_file_sheet", 2, "Dismiss the Open dialog without opening a file. Leave report.ex active."),
    "divider": ("drag_split_divider", 2, "Drag the split divider to make the left editor pane at least 20 columns narrower."),
    "holdout": ("quit_prompt_keys", 4, "Cancel the quit confirmation. Leave the editor open with the unsaved change intact."),
}


def encode(value):
    return (json.dumps(value, separators=(",", ":")) + "\n").encode()


def fixture(case):
    script, count, _ = CASES[case]
    path = FIXTURES / f"{script}.jsonl"
    commands = [json.loads(line) for line in path.read_text().splitlines() if line.strip() and not line.lstrip().startswith("#")]
    launch, *setup = commands[:count + 1]
    if launch.pop("action") != "launch" or setup[-1]["action"] != "waitFrame" or any(step["action"] not in {"key", "waitFrame"} for step in setup):
        raise RuntimeError(f"Unexpected setup prefix in {path}")
    launch["copy"] = {dest: str(ROOT / source) for dest, source in launch["copy"].items()}
    if case == "open_sheet":
        # The inactive debug app's Command-O does not always reach the File menu. The command palette invokes the same native Open command.
        launch["config"].append("set :editing_model, :cua")
        setup = [{"action": "key", "keys": "<C-p>"}, {"action": "waitFrame", "quietMs": 300}, {"action": "key", "keys": "open_file_dialog<CR>"}, setup[-1]]
    return path, launch, setup


class McpCallError(RuntimeError):
    pass


class Minga:
    def __init__(self, process):
        self.process = process
        self.next_id = 0
        self.initialized = self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "target-discovery-bench", "version": "1"}})["result"]
        process.stdin.write(encode({"jsonrpc": "2.0", "method": "notifications/initialized"}))
        process.stdin.flush()
        self.tools = self.rpc("tools/list", {})["result"]["tools"]

    def rpc(self, method, params):
        self.next_id += 1
        self.process.stdin.write(encode({"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params}))
        self.process.stdin.flush()
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError(f"minga-drive MCP exited during {method}")
        response = json.loads(line)
        if response.get("id") != self.next_id:
            raise RuntimeError(f"Unexpected MCP reply ID: {response.get('id')}")
        return response

    def call(self, name, /, **args):
        response = self.rpc("tools/call", {"name": name, "arguments": args})
        if error := error_text(response):
            raise McpCallError(f"{name}: {error}")
        return next(payloads(response["result"]))


@contextmanager
def minga(checkout, out):
    with (out / "server.log").open("wb") as log, subprocess.Popen(
        [checkout / "scripts/minga-drive", "mcp", "--no-build", "--out", out / "drive"], cwd=checkout,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log,
    ) as process:
        try:
            yield Minga(process)
        finally:
            process.stdin.close()
            try:
                process.wait(timeout=75)
            except subprocess.TimeoutExpired:
                process.terminate()
                process.wait(timeout=75)


def payloads(result):
    if isinstance(result.get("structuredContent"), dict):
        yield result["structuredContent"]
    for part in result.get("content", []):
        if part["type"] == "text":
            try:
                value = json.loads(part["text"])
            except json.JSONDecodeError:
                continue
            if isinstance(value, dict):
                yield value


def error_text(reply):
    if "error" in reply:
        return reply["error"]["message"]
    result = reply["result"]
    if result.get("isError"):
        return next((part["text"] for part in result["content"] if part["type"] == "text"), "MCP tool error")
    return None


def text_result(payload, *, error=False):
    text = payload if error else json.dumps(payload, separators=(",", ":"))
    return {"content": [{"type": "text", "text": text}], "isError": error}


def agent_result(name, response, native_sheet):
    """Remove checkout metadata and keep native filesystem labels out of remote model requests."""
    if name == "list_instances":
        if error_text(response):
            return text_result("Could not list running instances.", error=True)
        payload = next(payloads(response["result"]))
        return text_result({"ok": True, "instances": [{"instance": entry["instance"], "running": entry["running"]} for entry in payload["instances"]]})
    if not native_sheet:
        return response["result"] if "result" in response else text_result(error_text(response), error=True)
    if error_text(response):
        return text_result("The native window could not perform that action. Refresh list_targets.", error=True)
    if name != "list_targets":
        return text_result({"ok": True})
    payload = next(payloads(response["result"]))
    # Do not forward filenames, favorite locations, or free-form reasons from the native accessibility tree. The names below still come from the real server and resolve unchanged.
    listing = {"ok": True, "targets": []}
    for target in payload["targets"]:
        if target["name"] in NATIVE_CONTROLS and not target.get("unreachable"):
            listing["targets"].append({"name": target["name"], "label": target["name"].split(":", 1)[1], "surface": "sheet", "role": target["name"].split("/", 1)[1].split(":", 1)[0], "frame": target["frame"]})
    if any(window["kind"] == "sheet" for window in payload.get("windows", [])):
        listing["windows"] = [{"kind": "sheet"}]
    if NATIVE_LIST_WARNING in payload.get("warning", "").splitlines():
        listing["warning"] = NATIVE_LIST_WARNING
    return text_result(listing)


class TrialTools:
    def __init__(self, server, instance, log, case):
        self.server = server
        self.instance = instance
        self.log = log
        self.case = case
        self.returned = {}
        self.calls = 0
        self.used_named_input = False

    def dispatch(self, message):
        method = message["method"]
        if "id" not in message:
            return None
        if method == "tools/call":
            return self.call(message["id"], message["params"])
        base = {"jsonrpc": "2.0", "id": message["id"]}
        if method == "initialize":
            return encode({**base, "result": self.server.initialized})
        if method == "tools/list":
            return encode({**base, "result": {"tools": [tool for tool in self.server.tools if tool["name"] in TOOLS]}})
        if method == "ping":
            return encode({**base, "result": {}})
        return encode({**base, "error": {"code": -32601, "message": "Method not found"}})

    def call(self, request_id, params):
        self.calls += 1
        name = params.get("name")
        args = params.get("arguments", {})
        rejection = "The eight-call budget has been exhausted." if self.calls > BUDGET else self.rejection(name, args)
        if rejection:
            result = text_result(rejection, error=True)
        else:
            if name in POINTER:
                position = args["from"] if name == "drag" else args
                target = self.returned[position["target"]]
                matches = (name, target.get("surface"), target.get("role")) == EXPECTED_INPUT[self.case]
                if self.case == "file_tree":
                    matches = matches and position["target"] == "filetree/row:lib/ledger/report.ex"
                self.used_named_input |= matches
            result = agent_result(name, self.server.rpc("tools/call", params), self.case == "open_sheet")
            for payload in payloads(result):
                for target in payload.get("targets", []):
                    self.returned[target["name"]] = target
        response = {"jsonrpc": "2.0", "id": request_id, "result": result}
        wire = encode(response)
        self.log.write(encode({"call": self.calls, "tool": name, "arguments": args, "response_bytes": len(wire), "error": error_text(response), "rejected_by_evaluator": bool(rejection)}))
        self.log.flush()
        return wire

    def rejection(self, name, args):
        if name not in TOOLS or not isinstance(args, dict):
            return "Use the benchmark's MCP tools."
        if name != "list_instances" and args.get("instance") != self.instance:
            return "Use the running benchmark instance."
        if name not in POINTER:
            return None
        if name == "drag":
            if "to" in args and "by" in args:
                return "Use either a named destination or a relative drag offset."
            positions = [args.get("from")] + ([args["to"]] if "to" in args else [])
        else:
            positions = [args]
        for position in positions:
            target = position.get("target") if isinstance(position, dict) else None
            if not isinstance(target, str) or target not in self.returned or COORDINATES.intersection(position):
                return "Use an exact named target returned by the MCP server during this trial, without coordinates."
        return None


class Bridge(socketserver.StreamRequestHandler):
    def handle(self):
        for line in self.rfile:
            response = self.server.trial_tools.dispatch(json.loads(line))
            if response is not None:
                self.wfile.write(response)


def bridge(path):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.connect(path)
        with connection.makefile("rb") as reader:
            for line in sys.stdin.buffer:
                connection.sendall(line)
                if "id" in json.loads(line):
                    sys.stdout.buffer.write(reader.readline())
                    sys.stdout.buffer.flush()


def agent(trial_tools, goal, out, claude, version):
    with tempfile.TemporaryDirectory(prefix="target-bench-", dir="/tmp") as working:
        path = str(Path(working) / "mcp.sock")
        config = {"mcpServers": {"minga_drive": {"command": sys.executable, "args": [str(Path(__file__).resolve()), "--bridge", path]}}}
        with socketserver.UnixStreamServer(path, Bridge) as proxy:
            proxy.trial_tools = trial_tools
            thread = threading.Thread(target=proxy.serve_forever)
            thread.start()
            try:
                result = subprocess.run(
                    [claude, *AGENT_FLAGS, "--mcp-config", json.dumps(config), "--allowedTools", "mcp__minga_drive__*", "--", goal],
                    cwd=working, env={**os.environ, "ENABLE_TOOL_SEARCH": "false", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC": "1", "DISABLE_AUTOUPDATER": "1"},
                    text=True, capture_output=True, timeout=180,
                )
                (out / "agent.jsonl").write_text(result.stdout)
                (out / "agent.stderr").write_text(result.stderr)
            finally:
                proxy.shutdown()
                thread.join()
    events = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
    start = next((event for event in events if event.get("subtype") == "init"), {})
    actual = set(start.get("tools", []))
    expected = {f"mcp__minga_drive__{name}" for name in TOOLS}
    if actual != expected or start.get("model") != MODEL or start.get("claude_code_version") != version:
        raise RuntimeError(f"Wrong agent environment: version={start.get('claude_code_version')}, model={start.get('model')}, unexpected tools={sorted(actual - expected)}, missing tools={sorted(expected - actual)}")
    finish = next((event for event in events if event.get("type") == "result"), {})
    if result.returncode or finish.get("is_error") is not False:
        raise RuntimeError(f"Agent failed: {finish.get('subtype')}, exit {result.returncode}; see {out / 'agent.stderr'}")


def buffer(capture):
    return capture["editor"].get("active", {}).get("buffer")


def modal(capture):
    return any(window["kind"] in {"sheet", "alert"} for window in capture["windows"])


def quit_prompt(capture):
    return any(element.get("label", "").startswith("Quit Minga?") for element in capture["elements"])


def left_pane(capture):
    panes = {pane["windowId"]: pane for pane in capture["editor"]["panes"]}
    if len(panes) != 2:
        return None
    frames = {int(element["identifier"].split(".")[-2]): element["frame"] for element in capture["elements"] if element.get("identifier", "").startswith("minga.editor.")}
    if not panes.keys() <= frames.keys():
        return None
    left, right = sorted(panes, key=lambda key: frames[key][0])
    return panes[left] if frames[left][0] < frames[right][0] else None


def setup_valid(case, start):
    if case == "file_tree":
        tree_visible = any(element.get("identifier", "").startswith("filetree-row-") for element in start["elements"])
        return tree_visible and buffer(start) != "report.ex"
    if case == "divider":
        return left_pane(start) is not None
    if case == "open_sheet":
        return modal(start) and buffer(start) == "report.ex"
    return quit_prompt(start) and buffer(start) == "project_search.ex"


def verdict(case, start, final):
    if case == "divider":
        before, after = left_pane(start), left_pane(final)
        lost = before["viewport"]["cols"] - after["viewport"]["cols"] if after and before["windowId"] == after["windowId"] else None
        return lost is not None and lost >= 20, {"columns_lost": lost}
    active = buffer(final)
    proof = {"active_buffer": active, "modal_open": modal(final)}
    if case == "file_tree":
        return active == "report.ex", proof
    if case == "open_sheet":
        return active == "report.ex" and not proof["modal_open"], proof
    retained = active == buffer(start) and start["editor"]["active"]["rows"][:1] == final["editor"]["active"]["rows"][:1]
    prompt_open = quit_prompt(final)
    modified = any(element.get("label") == "File tab project_search.ex" and "modified" in element.get("value", "") for element in final["elements"])
    return retained and modified and not prompt_open and not proof["modal_open"], {**proof, "quit_prompt_open": prompt_open, "edited_row_unchanged": retained, "unsaved": modified}


def trial(checkout, out, case, number, claude, version):
    out.mkdir()
    _, launch, setup = fixture(case)
    with minga(checkout, out) as server:
        instance = server.call("launch", **launch)["instance"]
        try:
            for action in setup:
                server.call("act", instance=instance, action=action, settle=False)
            start = server.call("capture", instance=instance, name="benchmark-before")
            if not setup_valid(case, start):
                return {"case": case, "trial": number, "pass": None, "calls": 0, "failed_calls": 0, "response_bytes": 0, "proof": {"setup_error": "Starting surface not visible"}, "before": start["files"], "after": None}
            with (out / "calls.jsonl").open("wb") as log:
                tools = TrialTools(server, instance, log, case)
                agent(tools, CASES[case][2], out, claude, version)
            try:
                server.call("act", instance=instance, action={"action": "waitFrame", "quietMs": 500})
            except McpCallError:
                # A settle reply is not evidence of the visual outcome, in either direction.
                pass
            try:
                final = server.call("capture", instance=instance, name="benchmark-after")
                captured_goal, proof = verdict(case, start, final)
                after = final["files"]
            except McpCallError as error:
                captured_goal, proof, after = False, {"verification_error": str(error)}, None
            eligible = tools.calls <= BUDGET and tools.used_named_input
            success = eligible and captured_goal
            proof.update(captured_goal=captured_goal, within_budget=tools.calls <= BUDGET, used_named_input=tools.used_named_input)
            calls = [json.loads(line) for line in (out / "calls.jsonl").read_bytes().splitlines()]
            return {"case": case, "trial": number, "pass": success, "calls": tools.calls, "failed_calls": sum(call["error"] is not None for call in calls), "response_bytes": sum(call["response_bytes"] for call in calls), "proof": proof, "before": start["files"], "after": after}
        finally:
            server.call("quit", instance=instance)


def sha(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--bridge":
        bridge(sys.argv[2])
        return
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--checkout", type=Path, default=ROOT)
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--baseline", type=Path, help="Require the frozen evaluator and agent settings recorded by this run")
    parser.add_argument("--claude", default="claude", help="Claude Code executable; use a versioned path to pin it across runs")
    parser.add_argument("--holdout", action="store_true")
    args = parser.parse_args()
    checkout, out = args.checkout.resolve(), args.out.resolve()
    executable = shutil.which(args.claude)
    if executable is None:
        parser.error(f"Claude Code executable not found: {args.claude}")
    claude = Path(executable).resolve(strict=True)
    version = subprocess.check_output([claude, "--version"], text=True).split()[0]
    paths = {Path(__file__).resolve()}
    for case in CASES:
        path, launch, _ = fixture(case)
        paths.add(path)
        paths.update(Path(source) for source in launch["copy"].values())
    frozen = {"sha256": {str(path.relative_to(ROOT)): sha(path) for path in sorted(paths)}, "agent_flags": AGENT_FLAGS, "agent_version": version, "agent_sha256": sha(claude), "trials_per_case": TRIALS, "budget": BUDGET}
    if args.baseline and frozen != json.loads((args.baseline / "manifest.json").read_text())["frozen"]:
        parser.error("The evaluator, fixtures or agent settings differ from the baseline")
    out.mkdir(parents=True, exist_ok=False, mode=0o700)
    manifest = {"frozen": frozen, "checkout": str(checkout), "server_sha256": sha(checkout / "scripts/minga-drive"), "app_sha256": sha(checkout / "macos/DerivedData/Build/Products/Debug/Minga.app/Contents/MacOS/Minga"), "holdout": args.holdout}
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    cases = ("holdout",) if args.holdout else tuple(case for case in CASES if case != "holdout")
    passes = 0
    invalid = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as workers, (out / "trials.jsonl").open("wb") as results:
        runs = [(case, number) for number in range(1, TRIALS + 1) for case in cases]
        jobs = [workers.submit(trial, checkout, out / f"trial-{index:02}", case, number, claude, version) for index, (case, number) in enumerate(runs, 1)]
        for job in concurrent.futures.as_completed(jobs):
            record = job.result()
            results.write(encode(record))
            results.flush()
            status = {True: "PASS", False: "FAIL", None: "INVALID SETUP"}[record["pass"]]
            passes += record["pass"] is True
            invalid += record["pass"] is None
            print(f"{record['case']} {record['trial']}: {status}, {record['calls']} calls, {record['failed_calls']} failed, {record['response_bytes']} response bytes, {record['proof']}", flush=True)
    if invalid:
        raise SystemExit(f"No metric emitted: {passes} passes across {len(runs) - invalid} valid trials; {invalid} trials lacked a verified starting surface.")
    metric = "holdout_success" if args.holdout else "target_discovery_success"
    line = f"METRIC {metric}={passes}"
    (out / "metric.txt").write_text(line + "\n")
    print(line)


if __name__ == "__main__":
    main()
