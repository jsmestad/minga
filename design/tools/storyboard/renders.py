"""Storyboard renders: draw every built scenario on both frontends, compare with main's renders, build the page.

Usage, from the repository root:

  python3 design/tools/storyboard/renders.py render [--out DIR] [--check]
      Records every built scenario through the real editor (test/storyboard/render_test.exs) and draws the
      TUI frames with the Go renderer. Writes DIR/manifest.json, DIR/transcripts/ and DIR/renders/.
      --check runs the storyboard suite, exporting TUI packets from its text-grid checks.
  python3 design/tools/storyboard/renders.py render-macos [--out DIR]
      macOS only. Builds PreviewHost and draws every macOS transcript in DIR/transcripts to DIR/renders
      (a PNG for people and an accessibility export that the comparison reads).
  python3 design/tools/storyboard/renders.py baseline [--ref REF] [--dest DIR] [--require-compatible]
      Fetches the baseline for REF (default origin/main): the renders recorded for REF's newest commit that has them
      (the storyboard-baselines artifact, through `gh`), by the merge queue's CI run of that commit or main's. --require-compatible
      requires the same source tree as REF. Writes DIR (default _build/storyboard-baseline).
  python3 design/tools/storyboard/renders.py diff [--out DIR] [--baseline DIR] [--base REF] [--frontends tui,macos]
                                                  [--description FILE] [--check]
      Compares the renders with the baseline and lists the changed scenarios. With --description (a pull request
      description), also judges the pull request rules. Writes DIR/diff.json and DIR/diff.md. With --check, exit
      status 1 when a render is missing or unexpected, or, with a description, when renders changed but the change
      touches no UI path (UI_PATHS), a changed scenario is not listed under "Render changes", or a scenario changed
      on one frontend only without a reason for that frontend.
  python3 design/tools/storyboard/renders.py page [--out DIR] [--baseline DIR]
      Writes DIR/page/index.html: each changed scenario before and after on both frontends, then every scenario
      in rows and frontends in columns, and the journeys as frame strips.
  python3 design/tools/storyboard/renders.py record [--out DIR] [--baseline DIR] --dest DIR --commit SHA
                                                    [--frontends tui,macos]
      Main's and the merge queue's CI only. Writes this run's renders as the next baseline; a frontend the run did not
      draw keeps the previous baseline's frames.
  python3 design/tools/storyboard/renders.py comment [--out DIR] --pr N --page URL --run-url URL
      Posts or updates the pull request's one Storyboard renders comment, which links the before-and-after page.
  python3 design/tools/storyboard/renders.py describe-merge-group --base SHA --head-ref REF --dest FILE
      Merge queue CI only. Writes the current descriptions of every pull request in the merge group, each under its own
      heading, so `diff --description FILE` judges the group by the same rules as a pull request.

Baselines are never committed. The merge queue's CI run of a commit records its renders as the storyboard-baselines
artifact before the commit lands on main (main's own run records a commit that bypassed the queue), and a pull request
compares with the renders of its base commit. Boards are never a diff target.
See docs/design/storyboard.md, "Renders and baselines". Python 3.12+, standard library only; `gh` for `baseline`.
"""

import argparse
import difflib
import fnmatch
import hashlib
import html
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

ROOT = Path(__file__).resolve().parents[3]
BOARDS = ROOT / "design" / "boards"
DEFAULT_OUT = ROOT / "_build" / "storyboard"
DEFAULT_BASELINE = ROOT / "_build" / "storyboard-baseline"
BASELINE_ARTIFACT = "storyboard-baselines"
# The committed baseline store before #4663. A commit from before then is its own baseline.
LEGACY_BASELINES = "test/storyboard/baselines"
DEFAULT_REPO = os.environ.get("GITHUB_REPOSITORY", "getminga/minga")

# The paths that draw the UI. A pull request whose renders change must touch one of them; otherwise the change is an
# accident (a dependency bump, an LSP fix, a runtime change) and the Storyboard renders job fails. The editor layer is
# presentation as a whole (AGENTS.md, Layer 2); below it only the facts the frontends draw directly count: render
# models, frontend encoders, themes, highlighting, devicons, and the keymap that which-key lists. Add a path here,
# in the same pull request, when it really draws the UI.
UI_PATHS = (
    "lib/minga_editor/",
    "lib/minga/render_model/",
    "lib/minga/frontend/",
    "lib/minga/extensions/theme_packs",
    "lib/minga/config/theme_registry.ex",
    "lib/minga/language/",
    "lib/minga/keymap/",
    "priv/queries/",
    "macos/Sources/",
    "macos/Resources/",
    "go/tui/",
    "go/internal/",
    "go/go.mod",
    "go/go.sum",
    "generated/",
    "docs/design_tokens.toml",
    "docs/protocol_schema.toml",
    "docs/design/scenarios.toml",
    "design/tools/storyboard/",
    "test/storyboard/",
    "test/support/storyboard/",
    "test/fixtures/storyboard/",
)
FRONTENDS = ("tui", "macos")
JOURNEY_PREFIX = "journey."


class Failure(Exception):
    pass


def run(command, cwd=ROOT, env=None):
    print("+ " + " ".join(str(part) for part in command), flush=True)
    result = subprocess.run(command, cwd=cwd, env=env)
    if result.returncode != 0:
        raise Failure(f"command failed ({result.returncode}): {' '.join(str(part) for part in command)}")


def load_manifest(out):
    path = out / "manifest.json"
    if not path.is_file():
        raise Failure(f"{path} is missing; run `renders.py render` first")
    return json.loads(path.read_text())


# -- render ------------------------------------------------------------------


def extra_filenames(scenario, frontend, suffix):
    return {f"{frontend}-{target['theme']}-{target['size']}.{suffix}"
            for target in scenario.get("extra_targets", []) if target["frontend"] == frontend}


def target_filenames(manifest, scenario, frontend, suffix):
    return extra_filenames(scenario, frontend, suffix) | {
        f"{frontend}-{theme}-{target['size']}.{suffix}"
        for target in manifest["targets"] if target["frontend"] == frontend
        for theme in manifest["themes"]
    }


def check_scenario_transcripts(out):
    manifest = load_manifest(out)
    # Capture both frontends even for scenarios whose baseline is platform-specific.
    for scenario in manifest["scenarios"]:
        if scenario["status"] != "built":
            continue
        expected = {name for frontend in FRONTENDS
                    for name in target_filenames(manifest, scenario, frontend, "json")}
        directory = out / "transcripts" / scenario["id"]
        actual = {path.name for path in directory.iterdir()} if directory.is_dir() else set()
        missing = sorted(name for name in expected if not (directory / name).is_file())
        unexpected = sorted(actual - expected)
        if missing or unexpected:
            raise Failure(f"{scenario['id']} transcript targets: missing {missing}; unexpected {unexpected}")


def cmd_render(args):
    out = args.out
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    env = dict(os.environ, MIX_ENV="test", MINGA_STORYBOARD_OUT=str(out))
    env.pop("MINGA_STORYBOARD_REUSE_TUI", None)
    if args.check:
        env["MINGA_STORYBOARD_REUSE_TUI"] = "1"
        run(["mix", "test", "--warnings-as-errors", "--only", "storyboard", "test/storyboard"], env=env)
        check_scenario_transcripts(out)
    else:
        run(["mix", "test", "--only", "storyboard_export", "test/storyboard/render_test.exs"], env=env)
    renders = out / "renders"
    env = dict(os.environ, MINGA_STORYBOARD_TRANSCRIPTS=str(out / "transcripts"), MINGA_STORYBOARD_RENDERS=str(renders))
    run(["go", "test", "./internal/ui/", "-run", "^TestStoryboardRenders$", "-count=1"], cwd=ROOT / "go" / "tui", env=env)
    count = len(list(renders.glob("*/tui-*.txt")))
    print(f"rendered {count} TUI frames into {renders}")


def cmd_render_macos(args):
    out = args.out
    transcripts = sorted((out / "transcripts").glob("*/macos-*.json"))
    if not transcripts:
        raise Failure(f"no macOS transcripts under {out / 'transcripts'}; run `renders.py render` first")
    renders = out / "renders"
    jobs = [{"transcript": str(path), "output": str(renders / path.parent.name / path.stem)} for path in transcripts]
    tooltip_jobs = [job for job in jobs if Path(job["transcript"]).parent.name == "chrome.tooltip"]
    passive_jobs = [job for job in jobs if Path(job["transcript"]).parent.name != "chrome.tooltip"]
    if tooltip_jobs and (args.quarantine_native_tooltip or not args.interactive_tooltip):
        reason = "quarantined until #4614" if args.quarantine_native_tooltip else "requires --interactive-tooltip on a dedicated desktop"
        print(f"warning: skipping {len(tooltip_jobs)} native chrome.tooltip frames: {reason}", file=sys.stderr)
        jobs = passive_jobs
        tooltip_jobs = []
        if not jobs:
            return
    jobs_path = out / "macos-jobs.json"
    jobs_path.write_text(json.dumps(passive_jobs, indent=2) + "\n")
    derived = Path(os.environ.get("STORYBOARD_DERIVED_DATA", out / "DerivedData"))
    if not args.skip_build:
        if os.environ.get("MINGA_APP_PROTOCOL_PREGENERATED") != "1":
            run(["mix", "protocol.gen"])
        run(["xcodegen", "generate", "--quiet"], cwd=ROOT / "macos")
        run(["xcodebuild", "build", "-project", "macos/Minga.xcodeproj", "-scheme", "PreviewHost",
             "-configuration", "Debug", "-derivedDataPath", str(derived), "CODE_SIGNING_ALLOWED=NO", "-quiet"])
    binary = derived / "Build/Products/Debug/PreviewHost.app/Contents/MacOS/PreviewHost"
    if not binary.is_file():
        raise Failure(f"PreviewHost executable missing: {binary}")
    env = dict(os.environ, PREVIEW_VIEW="Storyboard", PREVIEW_STORYBOARD_JOBS=str(jobs_path),
               LC_ALL="en_US.UTF-8", TZ="UTC")
    if passive_jobs:
        run([str(binary)], env=env)
    # AppKit's help window can retain the previous editor window's tooltip position.
    for job in tooltip_jobs:
        run_native_tooltip(binary, [job], env)
    missing = [job["output"] for job in jobs if not Path(job["output"] + ".json").is_file()]
    if missing:
        raise Failure(f"PreviewHost did not write {len(missing)} renders, first {missing[0]}")
    print(f"rendered {len(jobs)} macOS frames into {renders}")


def check_render_sidecar(directory, frame, suffix, sidecar):
    path = directory / (frame.removesuffix(suffix) + sidecar)
    if not path.is_file() or path.stat().st_size == 0:
        raise Failure(f"missing render sidecar {directory.name}/{path.name}")


def check_frames(out, quarantine_native_tooltip):
    manifest = load_manifest(out)
    for scenario in manifest["scenarios"]:
        if scenario["status"] != "built":
            continue
        directory = out / "renders" / scenario["id"]
        for frontend, suffix, sidecar in (("tui", ".txt", ".parts.json"), ("macos", ".json", ".png")):
            if frontend not in expected_frontends(scenario):
                continue
            actual = set(render_files(directory, frontend))
            expected = target_filenames(manifest, scenario, frontend, suffix.removeprefix("."))
            if frontend == "macos" and scenario["id"] == "chrome.tooltip" and quarantine_native_tooltip and not actual:
                continue
            if actual != expected:
                raise Failure(f"{scenario['id']} render targets: missing {sorted(expected - actual)}; unexpected {sorted(actual - expected)}")
            for frame in sorted(actual):
                check_render_sidecar(directory, frame, suffix, sidecar)


def cmd_check_frames(args):
    check_frames(args.out, args.quarantine_native_tooltip)
    print("Both frontends produced their expected Storyboard frames and sidecars.")


def run_native_tooltip(binary, jobs, env):
    # Direct launch can post HID events; opening that same app bundle gives the existing process a key window.
    # Keep the passive batch out of this session. It needs neither foreground focus nor control of the pointer.
    with tempfile.TemporaryDirectory(prefix="minga-storyboard-tooltip-") as directory:
        # An activation race can launch a replacement. Give this run a private bundle so cleanup owns either PID.
        bundle = Path(directory) / binary.parents[2].name
        shutil.copytree(binary.parents[2], bundle, symlinks=True)
        executable = bundle / "Contents" / "MacOS" / binary.name
        receipt = Path(directory) / "ready"
        batch = Path(directory) / "jobs.json"
        batch.write_text(json.dumps(jobs))
        env = dict(env, PREVIEW_STORYBOARD_JOBS=str(batch), PREVIEW_TOOLTIP_READY=str(receipt))
        with subprocess.Popen([str(executable)], env=env, cwd=ROOT) as preview:
            try:
                deadline = time.monotonic() + 15
                while not receipt.is_file() and preview.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.05)
                if not receipt.is_file() or receipt.read_text() != str(preview.pid) or preview.poll() is not None:
                    raise Failure("the original PreviewHost did not present a tooltip activation receipt")
                subprocess.run(["/usr/bin/open", str(bundle)], env=env, check=True, timeout=5)
                if preview.wait(timeout=90) != 0:
                    raise Failure("PreviewHost failed native tooltip capture")
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
                raise Failure(f"native tooltip capture did not finish: {error}") from error
            finally:
                if preview.poll() is None:
                    preview.terminate()
                    try:
                        preview.wait(timeout=2)
                    except subprocess.TimeoutExpired:
                        preview.kill()
                        preview.wait()
                subprocess.run(["/usr/bin/pkill", "-TERM", "-f", f"^{re.escape(str(executable))}$"], check=False)


# -- baselines ---------------------------------------------------------------
#
# A baseline is a directory of renders, one folder per scenario, with baseline.json naming the commit that drew them.
# The merge queue's CI run of a commit records its renders as the storyboard-baselines artifact, and so does main's run
# of a commit that did not come through the queue; a pull request compares with the baseline of its base commit. A
# merge group's commit is the exact commit main fast-forwards to, so its recording is main's. One whose group never
# lands is never on main's first-parent history, which is the only history find_baseline searches. Before #4663 the baselines were committed in test/storyboard/baselines, so a base commit that still
# has that folder is its own baseline.


def render_files(scenario_dir, frontend):
    """The files a frontend renders for one scenario that a baseline pins: TUI text grids, macOS accessibility exports."""
    pattern = "tui-*.txt" if frontend == "tui" else "macos-*.json"
    return sorted(path.name for path in scenario_dir.glob(pattern)) if scenario_dir.is_dir() else []


def comparable(frontend, text):
    """The part of a render a baseline pins. macOS exports drop facts that describe the machine, not the frame."""
    if frontend == "tui":
        return text
    data = json.loads(text)
    stable = {key: data.get(key) for key in ("scenario", "theme", "size", "window", "grid", "parts", "elements")}
    if data.get("authorship"):
        stable["authorship"] = data["authorship"]
    return json.dumps(stable, sort_keys=True, indent=1)


def git(*command):
    result = subprocess.run(["git", *command], cwd=ROOT, capture_output=True, text=True)
    return result.stdout if result.returncode == 0 else None


def resolve_ref(ref):
    for candidate in (ref, f"origin/{ref}"):
        sha = git("rev-parse", "--verify", "--quiet", f"{candidate}^{{commit}}")
        if sha:
            return sha.strip()
    return None


def changed_paths(base):
    """The paths this change touches, from where it left base to the working tree, so a branch behind main does not
    count main's newer commits and a local run counts uncommitted edits."""
    fork = (git("merge-base", base, "HEAD") or "").strip()
    output = git("diff", "--name-only", "--no-renames", fork) if fork else None
    if output is None:
        raise Failure(f"cannot list the paths changed since {base}")
    return [line for line in output.splitlines() if line]


def paths_between(older, newer):
    output = git("diff", "--name-only", "--no-renames", older, newer)
    return None if output is None else [line for line in output.splitlines() if line]


def touches_ui(paths):
    return any(path.startswith(UI_PATHS) for path in paths)


def expected_frontends(scenario):
    return [frontend for frontend in FRONTENDS if frontend in scenario.get("frontends", FRONTENDS)]


def load_baseline_info(baseline):
    path = baseline / "baseline.json"
    return json.loads(path.read_text()) if path.is_file() else {}


def baseline_digests(baseline, scenario_id):
    """What the BEAM sent for each macOS frame of the baseline, so CI knows when macOS must draw again."""
    directory = baseline / scenario_id
    legacy = directory / "promotion.json"
    if legacy.is_file():
        return json.loads(legacy.read_text()).get("macos", {}).get("transcripts", {})
    return {name: json.loads((directory / name).read_text()).get("transcript_digest")
            for name in render_files(directory, "macos")}


def gh_api(path):
    result = subprocess.run(["gh", "api", path], cwd=ROOT, capture_output=True, text=True)
    if result.returncode != 0:
        raise Failure(f"gh api {path} failed: {result.stderr.strip()}")
    return json.loads(result.stdout)


MAIN_BRANCH = "main"
QUEUE_BRANCH_PREFIX = "gh-readonly-queue/main/"


def records_main(branch):
    """Whether a run on this branch records main's renders: main itself, or the merge queue's branch for main."""
    return branch == MAIN_BRANCH or (branch or "").startswith(QUEUE_BRANCH_PREFIX)


def recorded_baselines(repo):
    """Recorded baselines by commit, from main's runs and the merge queue's. A pull request's run never records one,
    and a fork's branch is neither."""
    found = {}
    data = gh_api(f"repos/{repo}/actions/artifacts?name={BASELINE_ARTIFACT}&per_page=100")
    for artifact in data.get("artifacts", []):
        run = artifact.get("workflow_run") or {}
        if (artifact.get("expired") or not records_main(run.get("head_branch"))
                or run.get("head_repository_id") != run.get("repository_id")):
            continue
        sha = run.get("head_sha")
        if sha not in found or artifact["created_at"] > found[sha]["created_at"]:
            found[sha] = artifact
    return found


def recording_runs(repo, sha):
    """The CI runs that may record this commit's renders: main's push runs and the merge queue's runs of it."""
    data = gh_api(f"repos/{repo}/actions/runs?head_sha={sha}&per_page=50")
    return [run for run in data.get("workflow_runs", [])
            if run.get("path") == ".github/workflows/ci.yml" and run.get("head_sha") == sha
            and ((run.get("event") in ("push", "schedule") and run.get("head_branch") == MAIN_BRANCH)
                 or (run.get("event") == "merge_group" and records_main(run.get("head_branch"))))
            and (run.get("head_repository") or {}).get("id") == (run.get("repository") or {}).get("id")]


def recorded_for(repo, sha):
    """The baseline recorded for one commit, found through its runs: the artifact list holds only the newest."""
    for run in recording_runs(repo, sha):
        data = gh_api(f"repos/{repo}/actions/runs/{run['id']}/artifacts?name={BASELINE_ARTIFACT}")
        for artifact in data.get("artifacts", []):
            if not artifact.get("expired"):
                return artifact
    return None


def backfilled_for(repo, sha):
    """Recover only the exact base, from a successful main dispatch of the recovery workflow."""
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        return None
    name = f"storyboard-baseline-backfill-{sha}"
    data = gh_api(f"repos/{repo}/actions/artifacts?name={name}&per_page=100")
    for artifact in sorted(data.get("artifacts", []), key=lambda item: item["created_at"], reverse=True):
        run_ref = artifact.get("workflow_run") or {}
        run_id = run_ref.get("id")
        repo_id = run_ref.get("repository_id")
        if (artifact.get("name") != name or artifact.get("expired") is not False
                or not repo_id or run_ref.get("head_repository_id") != repo_id or run_ref.get("head_branch") != MAIN_BRANCH
                or type(run_id) is not int or run_id < 1):
            continue
        run = gh_api(f"repos/{repo}/actions/runs/{run_id}")
        producer = run.get("head_sha")
        if (run.get("id") == run_id and run.get("path") == ".github/workflows/storyboard-backfill.yml"
                and run.get("event") == "workflow_dispatch" and run.get("head_branch") == MAIN_BRANCH
                and run.get("status") == "completed" and run.get("conclusion") == "success"
                and (run.get("repository") or {}).get("id") == repo_id
                and (run.get("head_repository") or {}).get("id") == repo_id
                and producer == run_ref.get("head_sha")
                and producer in (git("rev-list", "--first-parent", "refs/remotes/origin/main") or "").split()):
            return artifact
    return None


def has_committed_baselines(sha):
    return git("cat-file", "-e", f"{sha}:{LEGACY_BASELINES}") is not None


def extract_committed_baselines(sha, dest):
    archive = subprocess.run(["git", "archive", "--format=tar", sha, LEGACY_BASELINES], cwd=ROOT, capture_output=True)
    if archive.returncode != 0:
        raise Failure(f"cannot read {LEGACY_BASELINES} at {sha}")
    with tempfile.TemporaryDirectory() as directory, tarfile.open(fileobj=io.BytesIO(archive.stdout)) as tar:
        tar.extractall(directory, filter="data")
        shutil.copytree(Path(directory) / LEGACY_BASELINES, dest, dirs_exist_ok=True)


def download_baseline(repo, artifact, dest):
    with tempfile.TemporaryDirectory() as directory:
        archive = Path(directory) / "baseline.zip"
        with archive.open("wb") as handle:
            result = subprocess.run(["gh", "api", f"repos/{repo}/actions/artifacts/{artifact['id']}/zip"], cwd=ROOT,
                                    stdout=handle, stderr=subprocess.PIPE, text=False)
        if result.returncode != 0:
            raise Failure(f"cannot download {BASELINE_ARTIFACT} {artifact['id']}: {result.stderr.decode().strip()}")
        with archive.open("rb") as handle:
            digest = hashlib.file_digest(handle, "sha256").hexdigest()
        if artifact.get("digest") != f"sha256:{digest}":
            raise Failure(f"{BASELINE_ARTIFACT} {artifact['id']} failed archive digest verification")
        with zipfile.ZipFile(archive) as bundle:
            bundle.extractall(dest)


def find_baseline(ref, repo):
    """The newest recorded or committed baseline on ref's first-parent history."""
    commits = (git("rev-list", "--first-parent", "--max-count=200", ref) or "").split()
    if not commits:
        raise Failure(f"unknown revision {ref}")
    base = commits[0]
    if has_committed_baselines(base):
        return {"commit": base, "source": "git"}
    recorded = recorded_baselines(repo)
    if base not in recorded:
        artifact = recorded_for(repo, base)
        if artifact is not None:
            return {"commit": base, "source": "artifact", "artifact": artifact}
        artifact = backfilled_for(repo, base)
        if artifact is not None:
            return {"commit": base, "source": "backfill", "artifact": artifact}
    for sha in commits:
        if sha in recorded:
            return {"commit": sha, "source": "artifact", "artifact": recorded[sha]}
        if has_committed_baselines(sha):
            return {"commit": sha, "source": "git"}
    raise Failure(f"no recorded storyboard baseline in the last {len(commits)} commits of {ref}; run storyboard-backfill.yml for the exact base if its CI cannot record one")


def cmd_baseline(args):
    ref = resolve_ref(args.ref) or args.ref
    found = find_baseline(ref, args.repo)
    if args.require_compatible:
        commit = found["commit"]
        if commit != ref and paths_between(commit, ref) != []:
            raise Failure(f"no compatible storyboard baseline for {ref}; let CI record one or run storyboard-backfill.yml for this exact SHA (docs/design/storyboard.md)")
        if found["source"] == "artifact":
            artifact = found["artifact"]
            recording_id = (artifact.get("workflow_run") or {}).get("id")
            if not any(run["id"] == recording_id for run in recording_runs(args.repo, commit)):
                raise Failure(f"{BASELINE_ARTIFACT} {artifact['id']} was not recorded by trusted CI for {commit}")
    dest = args.dest
    if dest.exists():
        shutil.rmtree(dest)
    dest.mkdir(parents=True)
    if found["source"] == "git":
        extract_committed_baselines(found["commit"], dest)
    else:
        download_baseline(args.repo, found["artifact"], dest)
    info = load_baseline_info(dest)
    if found["source"] != "git" and info.get("commit") != found["commit"]:
        raise Failure(f"{BASELINE_ARTIFACT} {found['artifact']['id']} declares the wrong source commit")
    info.update(commit=found["commit"], source=found["source"], ref=ref)
    if found["source"] != "git":
        info["run"] = found["artifact"]["workflow_run"]["id"]
    (dest / "baseline.json").write_text(json.dumps(info, indent=2) + "\n")
    exact = found["commit"] == ref
    print(f"baseline for {ref[:12]}: {found['source']} at {found['commit'][:12]}{'' if exact else ' (an older commit)'} in {dest}")
    if args.github_output:
        with open(args.github_output, "a") as handle:
            handle.write(f"commit={found['commit']}\nexact={'true' if exact else 'false'}\n")
    return 0


def cmd_pinned_baseline(args):
    if not re.fullmatch(r"[1-9][0-9]*", args.artifact_id) or not re.fullmatch(r"[0-9a-f]{64}", args.digest):
        raise Failure("missing or invalid pinned Storyboard baseline ID or digest")
    artifact = {"id": args.artifact_id, "digest": f"sha256:{args.digest}"}
    download_baseline(args.repo, artifact, args.dest)
    info = load_baseline_info(args.dest)
    base = resolve_ref(args.ref)
    if not base or info.get("ref") != base or not info.get("commit"):
        raise Failure(f"pinned Storyboard baseline {args.artifact_id} does not describe {args.ref}")
    print(f"verified pinned Storyboard baseline {args.artifact_id} for {base[:12]}")
    return 0


# -- diff --------------------------------------------------------------------


# Inputs that change macOS frames without changing what the BEAM sends: the renderer's own tools and the window grid.
MACOS_INPUT_PATHS = ("design/tools/storyboard", "test/storyboard/macos_geometry.json")


def baseline_lags(baseline, base):
    """Whether main changed a UI path between the baseline's commit and base, so the baseline may predate them."""
    commit = load_baseline_info(baseline).get("commit")
    if not base or not commit or commit == base:
        return False
    paths = paths_between(commit, base)
    return paths is None or touches_ui(paths)


def macos_required(out, manifest, baseline, base):
    """Replay when a baseline target is added or removed, a transcript changes, or a macOS-only input changes."""
    if base is None or not baseline.is_dir():
        return True
    changed = subprocess.run(["git", "diff", "--quiet", base, "HEAD", "--", *MACOS_INPUT_PATHS], cwd=ROOT).returncode != 0
    if changed or baseline_lags(baseline, base):
        return True
    for scenario in manifest["scenarios"]:
        if scenario["status"] != "built" or "macos" not in expected_frontends(scenario):
            continue
        sid = scenario["id"]
        expected = target_filenames(manifest, scenario, "macos", "json")
        if set(render_files(baseline / sid, "macos")) != expected:
            return True
        recorded = baseline_digests(baseline, sid)
        for path in (out / "transcripts" / sid).glob("macos-*.json"):
            if recorded.get(path.name) != json.loads(path.read_text()).get("digest"):
                return True
    return False


# One "Render changes" line: `scenario-id`: reason, or `scenario-id` (macos only): reason. The id may be a pattern.
LISTING_LINE = re.compile(r"^\s*[-*+]\s+`?(?P<pattern>[\w.*?\[\]-]+)`?\s*(?:\((?P<frontend>tui|macos) only\))?\s*:\s*(?P<reason>\S.*)$",
                          re.IGNORECASE)
HEADING = re.compile(r"^\s{0,3}#{1,6}\s+(?P<title>.*?)\s*#*\s*$")


def parse_render_changes(body):
    """The "Render changes" section of a pull request description.

    One line per changed scenario: "- `scenario-id`: reason". A scenario that changed on one frontend only says which,
    with its reason on the same line: "- `scenario-id` (macos only): reason". An id may be a shell pattern such as
    `agent.*`. "None" says the change draws nothing differently. Returns the entries, the bullet lines that did not
    parse, and whether the section exists.
    """
    text = re.sub(r"<!--.*?-->", "", body or "", flags=re.DOTALL)
    entries, invalid, present, inside = [], [], False, False
    for line in text.splitlines():
        heading = HEADING.match(line)
        if heading:
            inside = heading.group("title").strip().lower() == "render changes"
            present = present or inside
            continue
        if not inside or not line.strip():
            continue
        match = LISTING_LINE.match(line)
        if match:
            frontend = match.group("frontend")
            entries.append({"pattern": match.group("pattern"), "frontend": frontend.lower() if frontend else None,
                            "reason": match.group("reason").strip()})
        elif re.match(r"^\s*[-*+]\s+", line) and line.strip(" -*+.").lower() != "none":
            invalid.append(line.strip())
    return {"present": present, "entries": entries, "invalid": invalid}


def judge(report, listing, touched_ui):
    """The pull request rules: every changed scenario is listed with a reason, a one-frontend change says why, and a
    change that touches no UI path draws nothing differently."""
    report["described"] = True
    report["touches_ui"] = touched_ui
    if report["changed"] and not touched_ui:
        report["no_ui_change"] = [entry["scenario"] for entry in report["changed"]]
    one_sided = {item["scenario"]: item["frontend"] for item in report["one_frontend"]}
    used = set()
    for entry in report["changed"]:
        sid = entry["scenario"]
        matches = [index for index, line in enumerate(listing["entries"]) if fnmatch.fnmatchcase(sid, line["pattern"])]
        used.update(matches)
        if not matches:
            report["unlisted"].append({"scenario": sid, "frontend": ", ".join(entry["frontends"])})
            continue
        entry["reason"] = listing["entries"][matches[0]]["reason"]
        only = one_sided.get(sid)
        if only is None:
            continue
        reasons = [listing["entries"][index] for index in matches if listing["entries"][index]["frontend"] == only]
        if reasons:
            report["platform_specific"].append({"scenario": sid, "frontend": only, "reason": reasons[0]["reason"]})
        else:
            report["parity_violations"].append({"scenario": sid, "frontend": only})
    report["listed_unchanged"] = [{"scenario": line["pattern"], "frontend": line["frontend"] or "both"}
                                  for index, line in enumerate(listing["entries"]) if index not in used]
    report["invalid_lines"] = listing["invalid"]


FAILURES = ("missing_render", "unexpected_render", "no_ui_change", "unlisted", "parity_violations")


def cmd_diff(args):
    out = args.out
    manifest = load_manifest(out)
    renders = out / "renders"
    baseline = args.baseline
    frontends = [frontend for frontend in args.frontends.split(",") if frontend]
    base = resolve_ref(args.base) if args.base else None
    if not baseline.is_dir():
        raise Failure(f"{baseline} is missing; fetch main's renders with `renders.py baseline` first")
    info = load_baseline_info(baseline)
    report = {"base": base, "baseline": {"commit": info.get("commit"), "source": info.get("source"),
                                         "lags": baseline_lags(baseline, base)},
              "frontends": frontends, "changed": [], "missing_render": [], "unexpected_render": [],
              "one_frontend": [], "pending": [], "quarantined": [], "described": False, "no_ui_change": [],
              "unlisted": [], "parity_violations": [], "platform_specific": [], "listed_unchanged": [],
              "invalid_lines": [], "macos_required": macos_required(out, manifest, baseline, base)}
    built = [scenario for scenario in manifest["scenarios"] if scenario["status"] == "built"]
    report["pending"] = [{"scenario": s["id"], "issue": s.get("issue"), "reason": s.get("reason")}
                         for s in manifest["scenarios"] if s["status"] != "built"]
    # A frontend CI did not draw because none of its inputs changed is unchanged by construction.
    judged = set(frontends) | set(args.assume_unchanged.split(",") if args.assume_unchanged else [])
    for scenario in built:
        sid = scenario["id"]
        changed_on = {}
        parity_changed_on = set()
        for frontend in expected_frontends(scenario):
            if frontend not in frontends:
                continue
            rendered = set(render_files(renders / sid, frontend))
            if not rendered and args.quarantine_native_tooltip and (sid, frontend) == ("chrome.tooltip", "macos"):
                report["quarantined"].append({"scenario": sid, "frontend": frontend, "reason": "Vision OCR, #4614"})
                continue
            suffix = "txt" if frontend == "tui" else "json"
            extra = extra_filenames(scenario, frontend, suffix)
            expected = target_filenames(manifest, scenario, frontend, suffix)
            for name in sorted(expected - rendered):
                report["missing_render"].append({"scenario": sid, "frontend": frontend, "file": name})
            for name in sorted(rendered - expected):
                report["unexpected_render"].append({"scenario": sid, "frontend": frontend, "file": name})
            targets = []
            for name in sorted(set(render_files(baseline / sid, frontend)) - expected):
                # A size, theme or target went away.
                targets.append({"file": name, "kind": "removed"})
                parity_changed_on.add(frontend)
            for name in sorted(rendered & expected):
                previous = baseline / sid / name
                if not previous.is_file():
                    targets.append({"file": name, "kind": "new"})
                    # A new compact capture adds coverage, not a change to an existing layout.
                    if name not in extra:
                        parity_changed_on.add(frontend)
                elif comparable(frontend, previous.read_text()) != comparable(frontend, (renders / sid / name).read_text()):
                    targets.append({"file": name, "kind": "changed"})
                    parity_changed_on.add(frontend)
            if targets:
                changed_on[frontend] = targets
        if changed_on:
            report["changed"].append({"scenario": sid, "frontends": changed_on})
        both = set(expected_frontends(scenario)) == set(FRONTENDS) and judged >= set(FRONTENDS)
        if both and len(parity_changed_on) == 1:
            (only,) = parity_changed_on
            report["one_frontend"].append({"scenario": sid, "frontend": only})
    if args.description:
        body = Path(args.description).read_text()
        judge(report, parse_render_changes(body), touches_ui(changed_paths(base or "HEAD")))
    (out / "diff.json").write_text(json.dumps(report, indent=2) + "\n")
    summary = diff_markdown(report)
    (out / "diff.md").write_text(summary)
    print(summary)
    if args.github_output:
        with open(args.github_output, "a") as handle:
            handle.write(f"macos_required={'true' if report['macos_required'] else 'false'}\n")
            handle.write(f"changed_count={len(report['changed'])}\n")
    if args.check and any(report[key] for key in FAILURES):
        return 1
    return 0


def frontends_label(entry):
    return ", ".join(f"{frontend} ({len(targets)} frames)" for frontend, targets in entry["frontends"].items())


def suggested_listing(report):
    """A "Render changes" section that lists every changed scenario, for the author to fill in the reasons."""
    one_sided = {item["scenario"]: item["frontend"] for item in report["one_frontend"]}
    lines = ["## Render changes", ""]
    for entry in report["changed"]:
        only = one_sided.get(entry["scenario"])
        qualifier = f" ({only} only)" if only else ""
        lines.append(f"- `{entry['scenario']}`{qualifier}: {entry.get('reason') or 'why it changed'}")
    return lines if report["changed"] else ["## Render changes", "", "None."]


def diff_markdown(report):
    lines = ["## Storyboard renders", ""]
    info = report["baseline"]
    commit = (info.get("commit") or "unknown")[:12]
    lines.append(f"Compared with main's renders at `{commit}` ({info.get('source') or 'unknown source'}) for: "
                 f"{', '.join(report['frontends'])}.")
    if info.get("lags"):
        lines += ["", f"Main's renders for the base commit were not recorded, so this compares with `{commit}`. Main "
                  "changed a UI path since then, so some changes below may come from main. Rerun this job once main's "
                  "CI run for the base commit has recorded its renders."]
    lines.append("")
    lines.append(f"**Changed scenarios: {len(report['changed'])}**")
    for entry in report["changed"]:
        reason = f": {entry['reason']}" if entry.get("reason") else ""
        lines.append(f"- `{entry['scenario']}`: {frontends_label(entry)}{reason}")
    if report["no_ui_change"]:
        lines += ["", f"**Renders changed but this change touches no UI path: {len(report['no_ui_change'])}**",
                  "An accidental render change. Find what changed them, or, when the path does draw the UI, add it to "
                  "UI_PATHS in design/tools/storyboard/renders.py."]
    sections = [
        ("missing_render", "Expected renders that were not produced"),
        ("unexpected_render", "Renders outside the scenario's targets"),
        ("unlisted", "Changed but not listed under \"Render changes\" in the pull request description"),
        ("parity_violations", "Changed on one frontend only, without a reason for that frontend in the description"),
        ("platform_specific", "Changed on one frontend only, with a reason"),
        ("listed_unchanged", "Listed in the description but unchanged (a note, not a failure)"),
        ("quarantined", "Explicitly skipped, not verified"),
    ]
    for key, title in sections:
        if report.get(key):
            lines += ["", f"**{title}: {len(report[key])}**"]
            for entry in report[key]:
                detail = entry.get("file") or entry.get("reason") or ""
                lines.append(f"- `{entry['scenario']}` {entry['frontend']} {detail}".rstrip())
    if report.get("invalid_lines"):
        lines += ["", "**Lines under \"Render changes\" that are not `- `scenario-id`: reason`:**"]
        lines += [f"- {line}" for line in report["invalid_lines"]]
    if report["described"] and any(report[key] for key in ("unlisted", "parity_violations", "invalid_lines")):
        lines += ["", "Put this in the pull request description, with a reason on each line, then rerun this job:", "",
                  "```markdown", *suggested_listing(report), "```"]
    lines += ["", f"Pending scenarios (not rendered, never failures): {len(report['pending'])}", ""]
    return "\n".join(lines)


# -- record ------------------------------------------------------------------


def cmd_record(args):
    """Writes this run's renders as the next baseline. A frontend this run did not draw keeps the previous baseline's
    frames, because CI draws a frontend whenever one of its inputs changed."""
    out = args.out
    manifest = load_manifest(out)
    drawn = [frontend for frontend in args.frontends.split(",") if frontend]
    dest = args.dest
    if dest.exists():
        shutil.rmtree(dest)
    renders = out / "renders"
    if args.verify_sidecars:
        for scenario in manifest["scenarios"]:
            if scenario["status"] != "built":
                continue
            directory = renders / scenario["id"]
            for frontend, suffix, sidecar in (("tui", ".txt", ".parts.json"), ("macos", ".json", ".png")):
                for frame in render_files(directory, frontend):
                    check_render_sidecar(directory, frame, suffix, sidecar)
    shutil.copytree(renders, dest)
    carried = [frontend for frontend in FRONTENDS if frontend not in drawn]
    if carried and not args.baseline.is_dir():
        raise Failure(f"{', '.join(carried)} not drawn and there is no previous baseline to keep the frames from")
    built = sorted(s["id"] for s in manifest["scenarios"] if s["status"] == "built")
    for frontend in FRONTENDS:
        for directory in sorted(path for path in args.baseline.glob("*") if path.is_dir()):
            # A drawn frontend keeps only the frames of a built scenario it skipped, such as a quarantined replay.
            skipped = directory.name in built and not any((dest / directory.name).glob(f"{frontend}-*"))
            if frontend not in carried and not skipped:
                continue
            for path in directory.glob(f"{frontend}-*"):
                (dest / directory.name).mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, dest / directory.name / path.name)
    info = {"commit": args.commit, "drawn": drawn, "carried": carried, "scenarios": built}
    (dest / "baseline.json").write_text(json.dumps(info, indent=2) + "\n")
    print(f"recorded the renders of {args.commit[:12]} as the baseline in {dest} (carried: {', '.join(carried) or 'none'})")
    return 0


# -- comment -----------------------------------------------------------------

COMMENT_MARKER = "<!-- storyboard-renders -->"
COMMENT_LIMIT = 60000


def comment_body(report, page, run_url, diff_status, audit_status):
    """The one Storyboard renders comment on a pull request: the verdict, the link to the before-and-after page and
    the job summary, then the full report folded away."""
    failed = diff_status != "0" or audit_status != "0"
    changed = len(report["changed"])
    verdict = "fails" if failed else "passes"
    lines = [COMMENT_MARKER, "### Storyboard renders", "",
             f"**{changed} changed scenario{'' if changed == 1 else 's'}** against main at "
             f"`{(report['baseline'].get('commit') or 'unknown')[:12]}`; the render gate {verdict}.", "",
             f"[Before-and-after page]({page}) (download it, then open `page/index.html`) · [Job summary]({run_url})"]
    if audit_status != "0":
        lines += ["", "The layout audit has a finding without an exception; the job summary lists it."]
    report_text = diff_markdown(report)
    if len(report_text) > COMMENT_LIMIT:
        report_text = report_text[:COMMENT_LIMIT] + "\n\n(cut; the job summary has the rest)"
    lines += ["", "<details><summary>Report</summary>", "", report_text, "", "</details>", ""]
    return "\n".join(lines)


def cmd_comment(args):
    """Posts the comment, or replaces the one an earlier run posted."""
    report = json.loads((args.out / "diff.json").read_text())
    body = comment_body(report, args.page, args.run_url, args.diff_status, args.audit_status)
    listing = subprocess.run(["gh", "api", "--paginate", f"repos/{args.repo}/issues/{args.pr}/comments", "-q",
                              f'.[] | select(.body | contains("{COMMENT_MARKER}")) | .id'],
                             cwd=ROOT, capture_output=True, text=True)
    if listing.returncode != 0:
        raise Failure(f"cannot read the pull request comments: {listing.stderr.strip()}")
    existing = listing.stdout.split()
    if existing:
        command = ["gh", "api", "-X", "PATCH", f"repos/{args.repo}/issues/comments/{existing[0]}", "--input", "-"]
    else:
        command = ["gh", "api", "-X", "POST", f"repos/{args.repo}/issues/{args.pr}/comments", "--input", "-"]
    result = subprocess.run(command, cwd=ROOT, input=json.dumps({"body": body}), capture_output=True, text=True)
    if result.returncode != 0:
        raise Failure(f"cannot post the comment: {result.stderr.strip()}")
    print(json.loads(result.stdout).get("html_url"))
    return 0


# -- merge group -------------------------------------------------------------

# A merge group's head ref: refs/heads/gh-readonly-queue/<branch>/pr-<number>-<base sha>.
QUEUE_REF = re.compile(r"(?:^|/)gh-readonly-queue/(?P<branch>.+)/pr-(?P<number>\d+)-[0-9a-f]+$")

MERGE_QUEUE_QUERY = """
query($owner: String!, $name: String!, $branch: String!) {
  repository(owner: $owner, name: $name) {
    mergeQueue(branch: $branch) {
      entries(first: 100) { nodes { headCommit { oid } pullRequest { number } } }
    }
  }
}
"""


def gh_graphql(query, **variables):
    command = ["gh", "api", "graphql", "-f", f"query={query}"]
    for name, value in variables.items():
        command += ["-f", f"{name}={value}"]
    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
    if result.returncode != 0:
        raise Failure(f"gh api graphql failed: {result.stderr.strip()}")
    return json.loads(result.stdout)


def group_commits(base):
    """The commits the merge queue added on top of base, one or more per pull request in the group."""
    output = git("rev-list", "--first-parent", f"{base}..HEAD")
    if output is None:
        raise Failure(f"cannot list the merge group's commits after {base}")
    return set(output.split())


def merge_group_pull_requests(repo, base, head_ref):
    """Every pull request whose changes the merge group carries: the one the group was built for, the ones queued ahead
    of it, and the ones ahead of it that merged while this group ran. A pull request this misses leaves its render
    changes unlisted, which fails the gate, so a miss is never a silent pass."""
    match = QUEUE_REF.search(head_ref)
    if not match:
        raise Failure(f"{head_ref!r} is not a merge queue ref")
    numbers = {int(match.group("number"))}
    commits = group_commits(base)
    owner, name = repo.split("/", 1)
    data = gh_graphql(MERGE_QUEUE_QUERY, owner=owner, name=name, branch=match.group("branch"))
    queue = (((data.get("data") or {}).get("repository") or {}).get("mergeQueue") or {}).get("entries") or {}
    for entry in queue.get("nodes") or []:
        if (entry.get("headCommit") or {}).get("oid") in commits and entry.get("pullRequest"):
            numbers.add(entry["pullRequest"]["number"])
    # An entry ahead that merged has left the queue; main now holds its merge commit, which this group also carries.
    for sha in sorted(commits):
        for pull in gh_api(f"repos/{repo}/commits/{sha}/pulls"):
            if pull.get("merged_at") and pull.get("merge_commit_sha") in commits:
                numbers.add(pull["number"])
    return sorted(numbers)


def merge_group_description(repo, numbers):
    """Each description under its own heading, so a Render changes section never runs on into the next one."""
    parts = []
    for number in numbers:
        body = gh_api(f"repos/{repo}/pulls/{number}").get("body") or ""
        parts.append(f"# Pull request #{number}\n\n{body.rstrip()}\n")
    return "\n".join(parts)


def cmd_describe_merge_group(args):
    numbers = merge_group_pull_requests(args.repo, args.base, args.head_ref)
    args.dest.write_text(merge_group_description(args.repo, numbers))
    print(f"merge group descriptions: {', '.join(f'#{number}' for number in numbers)}")
    return 0


# -- page --------------------------------------------------------------------

PAGE_CSS = """
:root { color-scheme: light dark; --bg: #f6f6f4; --fg: #1d1d1f; --muted: #6e6e73; --line: #d2d2d7; --card: #ffffff;
        --changed: #c2410c; --pending: #8e8e93; }
@media (prefers-color-scheme: dark) { :root { --bg: #161618; --fg: #f2f2f7; --muted: #a1a1a6; --line: #3a3a3c;
        --card: #1f1f22; --changed: #fb923c; --pending: #8e8e93; } }
body { margin: 0; padding: 24px; background: var(--bg); color: var(--fg); font: 14px/1.45 -apple-system, system-ui, sans-serif; }
h1 { font-size: 20px; margin: 0 0 4px; } h2 { font-size: 16px; margin: 32px 0 8px; }
.meta { color: var(--muted); margin-bottom: 16px; }
.themes { position: sticky; top: 0; background: var(--bg); padding: 8px 0; z-index: 2; border-bottom: 1px solid var(--line); }
.themes label { margin-right: 16px; cursor: pointer; }
table { border-collapse: collapse; }
th, td { border-bottom: 1px solid var(--line); padding: 8px; vertical-align: top; text-align: left; }
th { font-weight: 600; font-size: 12px; color: var(--muted); }
.scenario { min-width: 220px; max-width: 260px; }
.scenario code { font-weight: 600; }
.badge { display: inline-block; font-size: 11px; padding: 0 6px; border-radius: 4px; border: 1px solid currentColor; margin: 2px 4px 0 0; }
.changed { color: var(--changed); } .pending { color: var(--pending); }
pre.tui { margin: 0; font: 7px/1.25 ui-monospace, Menlo, monospace; white-space: pre; border-radius: 4px; overflow: hidden; }
pre.tui.wide { font-size: 6px; }
img.mac { width: 360px; border-radius: 6px; border: 1px solid var(--line); display: block; }
.frame { display: none; } body[data-theme] .frame.on { display: block; }
.strip { display: flex; gap: 16px; overflow-x: auto; padding-bottom: 8px; }
.strip figure { margin: 0; } figcaption { font-size: 12px; color: var(--muted); margin-top: 4px; }
details pre { font-size: 11px; max-height: 320px; overflow: auto; background: var(--card); padding: 8px; }
a { color: inherit; }
"""

PAGE_JS = """
for (const input of document.querySelectorAll('input[name=theme]')) {
  input.addEventListener('change', () => select(input.value));
}
function select(theme) {
  document.body.dataset.theme = theme;
  for (const frame of document.querySelectorAll('.frame')) frame.classList.toggle('on', frame.dataset.theme === theme);
}
select(document.querySelector('input[name=theme]:checked').value);
"""


def parse_tui(path):
    """Reads a TUI frame file: the text rows and the style runs per row."""
    rows, styles, section = [], {}, None
    size = (0, 0)
    for line in path.read_text().splitlines():
        if line.startswith("# size: "):
            cols, rows_count = line[len("# size: "):].split("x")
            size = (int(cols), int(rows_count))
        if line.startswith("## text"):
            section = "text"
            continue
        if line.startswith("## styles"):
            section = "styles"
            continue
        if section == "text":
            rows.append(line)
        elif section == "styles" and line:
            row, span, fg, bg, attrs = line.split(" ")
            start, end = (int(part) for part in span.split("-"))
            styles.setdefault(int(row), []).append((start, end, fg, bg, attrs))
    return size, rows, styles


def tui_html(path):
    (cols, _), rows, styles = parse_tui(path)
    out = []
    for index, text in enumerate(rows):
        cells = list(text) + [" "] * max(0, cols - len(text))
        runs = styles.get(index) or [(0, cols - 1, "#000000", "#ffffff", "-")]
        position = 0
        for start, end, fg, bg, attrs in runs:
            # A wide glyph takes two cells but one character, so walk characters against cell spans approximately.
            width = end - start + 1
            chunk = "".join(cells[position:position + width])
            position += width
            style = f"color:{fg};background:{bg}"
            if "bold" in attrs:
                style += ";font-weight:700"
            if "underline" in attrs:
                style += ";text-decoration:underline"
            if "faint" in attrs:
                style += ";opacity:.7"
            out.append(f'<span style="{style}">{html.escape(chunk)}</span>')
        out.append("\n")
    wide = " wide" if cols > 120 else ""
    return f'<pre class="tui{wide}">{"".join(out)}</pre>'


def copy_asset(source, page_dir, relative):
    target = page_dir / relative
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(source, target)
    return relative


def frame_cell(sid, frontend, theme, size, renders, page_dir):
    name = f"{frontend}-{theme}-{size}"
    if frontend == "tui":
        path = renders / sid / f"{name}.txt"
        if not path.is_file():
            return '<span class="pending">not rendered</span>'
        return tui_html(path)
    png = renders / sid / f"{name}.png"
    if not png.is_file():
        return '<span class="pending">not rendered in this run</span>'
    relative = copy_asset(png, page_dir, f"macos/{sid}/{name}.png")
    return f'<a href="{relative}"><img class="mac" src="{relative}" alt="{html.escape(sid)} on macOS at {size} pt, {theme}"></a>'


def file_cell(directory, sid, name, page_dir, prefix):
    """One frame from a render directory by file name: a TUI grid, or the PNG beside a macOS export."""
    if name.startswith("tui-"):
        path = directory / sid / name
        return tui_html(path) if path.is_file() else None
    png = directory / sid / (name.removesuffix(".json") + ".png")
    if not png.is_file():
        return None
    relative = copy_asset(png, page_dir, f"{prefix}/{sid}/{png.name}")
    return f'<a href="{relative}"><img class="mac" src="{relative}" alt="{html.escape(sid)} {html.escape(png.stem)}"></a>'


def before_after(report, manifest, renders, baseline, page_dir):
    """Each changed scenario on both frontends: every changed frame before and after, and one frame of a frontend
    that did not change."""
    scenarios = {scenario["id"]: scenario for scenario in manifest["scenarios"]}
    commit = (report["baseline"].get("commit") or "the baseline")[:12]
    parts = [f"<h2>Before and after ({len(report['changed'])} changed)</h2>"]
    if not report["changed"]:
        parts.append('<p class="meta">No scenario draws differently from main.</p>')
    kinds = {"new": "new frame", "removed": "frame removed", "changed": "changed"}
    for entry in report["changed"]:
        sid = entry["scenario"]
        reason = f' <span class="meta">{html.escape(entry["reason"])}</span>' if entry.get("reason") else ""
        parts.append(f"<h3><code>{html.escape(sid)}</code>{reason}</h3>")
        parts.append(f"<table><tr><th>Frame</th><th>Before (main at {html.escape(commit)})</th><th>After</th></tr>")
        for frontend in expected_frontends(scenarios.get(sid, {})):
            frames = entry["frontends"].get(frontend)
            if frames is None:
                names = render_files(renders / sid, frontend) or render_files(baseline / sid, frontend)
                if names:
                    cell = file_cell(renders, sid, names[0], page_dir, "after") or file_cell(
                        baseline, sid, names[0], page_dir, "before") or '<span class="pending">no image</span>'
                    parts.append(f"<tr><td>{html.escape(names[0])}<br>{frontend} unchanged</td><td colspan=2>{cell}</td></tr>")
                continue
            for frame in frames:
                name = frame["file"]
                before = file_cell(baseline, sid, name, page_dir, "before") or '<span class="pending">none</span>'
                after = file_cell(renders, sid, name, page_dir, "after") or '<span class="pending">none</span>'
                parts.append(f"<tr><td>{html.escape(name)}<br>{kinds[frame['kind']]}</td><td>{before}</td><td>{after}</td></tr>")
        parts.append("</table>")
    return parts


def board_links(scenario, page_dir):
    links = []
    for frontend, board in sorted((scenario.get("boards") or {}).items()):
        source = BOARDS / board
        if source.is_file():
            relative = copy_asset(source, page_dir, f"boards/{board}")
            links.append(f'<a href="{relative}">{html.escape(frontend)} board</a>')
    return " · ".join(links) or '<span class="pending">no board</span>'


def cmd_page(args):
    out = args.out
    manifest = load_manifest(out)
    renders = out / "renders"
    baseline = args.baseline
    page_dir = out / "page"
    if page_dir.exists():
        shutil.rmtree(page_dir)
    page_dir.mkdir(parents=True)
    report = json.loads((out / "diff.json").read_text()) if (out / "diff.json").is_file() else None
    changed = {entry["scenario"]: entry for entry in (report or {}).get("changed", [])}
    themes = manifest["themes"]
    targets = manifest["targets"]
    built = [s for s in manifest["scenarios"] if s["status"] == "built"]
    pending = [s for s in manifest["scenarios"] if s["status"] != "built"]

    parts = ["<!doctype html><html lang=en><meta charset=utf-8>",
             '<meta name=viewport content="width=device-width, initial-scale=1">',
             "<title>Minga storyboard</title>", f"<style>{PAGE_CSS}</style><body>",
             "<h1>Minga storyboard</h1>",
             f'<div class="meta">{len(built)} scenarios rendered, {len(pending)} pending, '
             f'{len(changed)} changed against main at '
             f'{html.escape(str(((report or {}).get("baseline") or {}).get("commit") or "no baseline")[:12])}. '
             "Boards are structural references; main's renders are the baselines.</div>",
             '<div class="themes">Theme: ']
    for index, theme in enumerate(themes):
        checked = " checked" if index == 0 else ""
        parts.append(f'<label><input type=radio name=theme value="{theme}"{checked}> {html.escape(theme)}</label>')
    parts.append("</div>")
    if report:
        parts += before_after(report, manifest, renders, baseline, page_dir)

    parts.append("<h2>Scenarios</h2><table><tr><th>Scenario</th>")
    for target in targets:
        unit = "" if target["frontend"] == "tui" else " pt"
        parts.append(f"<th>{'TUI' if target['frontend'] == 'tui' else 'macOS'} {target['size']}{unit}</th>")
    parts.append("</tr>")
    for scenario in built:
        sid = scenario["id"]
        badges = ""
        if sid in changed:
            badges += '<span class="badge changed">changed: ' + ", ".join(changed[sid]["frontends"]) + "</span>"
        parts.append(f'<tr><td class="scenario"><code>{html.escape(sid)}</code>{badges}<br>'
                     f'{html.escape(scenario["title"])}<br>{board_links(scenario, page_dir)}</td>')
        for target in targets:
            if target["frontend"] not in expected_frontends(scenario):
                parts.append(f'<td class="pending">{html.escape(scenario.get("platform_only_reason") or "not on this frontend")}</td>')
                continue
            cells = []
            for theme in themes:
                cell = frame_cell(sid, target["frontend"], theme, target["size"], renders, page_dir)
                if target["frontend"] == "macos":
                    for compact in scenario.get("extra_targets", []):
                        if compact["theme"] == theme and compact["frontend"] == "macos":
                            size = compact["size"]
                            cell += f'<figure>{frame_cell(sid, "macos", theme, size, renders, page_dir)}<figcaption>Compact, {size} pt</figcaption></figure>'
                cells.append(f'<div class="frame" data-theme="{theme}">{cell}</div>')
            parts.append(f'<td>{"".join(cells)}</td>')
        parts.append("</tr>")
    parts.append("</table>")

    parts.append("<h2>Journeys</h2>")
    strip_theme = manifest["strip_theme"]
    for journey in manifest["journeys"]:
        outcome = journey["outcome"]
        note = "" if outcome == "complete" else f' <span class="pending">stops at {html.escape(journey.get("pending_scenario", ""))}, pending #{journey.get("issue")}</span>'
        parts.append(f"<h3>{html.escape(journey['name'])}{note}</h3>")
        if not journey["frames"]:
            parts.append('<p class="pending">No frame is built yet.</p>')
            continue
        parts.append('<div class="strip">')
        for frame in journey["frames"]:
            label = html.escape(frame["keys"] or "start")
            for target in targets:
                if target["size"] not in ("120x40", "1440"):
                    continue
                cell = frame_cell(frame["name"], target["frontend"], strip_theme, target["size"], renders, page_dir)
                parts.append(f"<figure>{cell}<figcaption>{label} → {html.escape(frame['scenario'])}, "
                             f"{'TUI' if target['frontend'] == 'tui' else 'macOS'}</figcaption></figure>")
        parts.append("</div>")

    parts.append(f"<h2>Pending ({len(pending)})</h2><table><tr><th>Scenario</th><th>Waits on</th><th>Board</th></tr>")
    for scenario in pending:
        issue = f"#{scenario['issue']}" if scenario.get("issue") else ""
        parts.append(f'<tr><td><code>{html.escape(scenario["id"])}</code><br>{html.escape(scenario["title"])}</td>'
                     f'<td class="pending">{issue} {html.escape(scenario.get("reason") or "")}</td>'
                     f"<td>{board_links(scenario, page_dir)}</td></tr>")
    parts.append("</table>")

    if report:
        parts.append("<h2>Diff report</h2><details open><pre>" + html.escape(diff_markdown(report)) + "</pre></details>")
        for entry in report["changed"]:
            for frontend, frames in entry["frontends"].items():
                if frontend != "tui":
                    continue
                for frame in frames:
                    if frame["kind"] != "changed":
                        continue
                    current = (renders / entry["scenario"] / frame["file"]).read_text().splitlines()
                    previous_path = baseline / entry["scenario"] / frame["file"]
                    previous = previous_path.read_text().splitlines() if previous_path.is_file() else []
                    text = "\n".join(difflib.unified_diff(previous, current, "baseline", "render", lineterm="", n=1))
                    parts.append(f"<details><summary>{html.escape(entry['scenario'])} {html.escape(frame['file'])}</summary>"
                                 f"<pre>{html.escape(text)}</pre></details>")
    audit_report = out / "audit.md"
    if audit_report.is_file():
        parts.append("<h2>Layout audit</h2><details open><pre>" + html.escape(audit_report.read_text()) + "</pre></details>")
    parts.append(f"<script>{PAGE_JS}</script></body></html>")
    (page_dir / "index.html").write_text("".join(parts))
    print(f"wrote {page_dir / 'index.html'}")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    def add(name):
        command = sub.add_parser(name)
        command.add_argument("--out", type=Path, default=DEFAULT_OUT)
        return command

    render = add("render")
    render.add_argument("--check", action="store_true", help="run the storyboard suite while recording transcripts")
    macos = add("render-macos")
    macos.add_argument("--skip-build", action="store_true", help="reuse the PreviewHost in STORYBOARD_DERIVED_DATA")
    macos.add_argument("--interactive-tooltip", action="store_true",
                       help="allow PreviewHost to take focus and send mouse motion on a dedicated desktop")
    fetch = add("baseline")
    fetch.add_argument("--ref", default="main", help="the commit whose baseline to fetch (default main)")
    fetch.add_argument("--dest", type=Path, default=DEFAULT_BASELINE)
    fetch.add_argument("--require-compatible", action="store_true",
                       help="require a baseline with no render input changes between its commit and REF")
    fetch.add_argument("--repo", default=DEFAULT_REPO)
    fetch.add_argument("--github-output", default=None)
    pinned = add("pinned-baseline")
    pinned.add_argument("--ref", required=True)
    pinned.add_argument("--dest", type=Path, required=True)
    pinned.add_argument("--artifact-id", required=True)
    pinned.add_argument("--digest", required=True)
    pinned.add_argument("--repo", default=DEFAULT_REPO)
    diff = add("diff")
    diff.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE)
    diff.add_argument("--base", default="main", help="the base revision: the pull request rules judge base...HEAD")
    diff.add_argument("--frontends", default="tui,macos")
    diff.add_argument("--description", default=None, help="a file with the pull request description; judges the PR rules")
    diff.add_argument("--check", action="store_true", help="exit 1 on a missing render or a broken pull request rule")
    diff.add_argument("--github-output", default=None)
    diff.add_argument("--assume-unchanged", default="", help="frontends CI skipped because none of their inputs changed")
    check_frames = add("check-frames")
    for command in (macos, diff, check_frames):
        command.add_argument("--quarantine-native-tooltip", action="store_true", help="skip only the native chrome.tooltip replay pending #4614")
    page = add("page")
    page.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE)
    comment = add("comment")
    comment.add_argument("--pr", required=True)
    comment.add_argument("--page", required=True, help="the URL of the storyboard-page artifact")
    comment.add_argument("--run-url", required=True)
    comment.add_argument("--diff-status", default="0")
    comment.add_argument("--audit-status", default="0")
    comment.add_argument("--repo", default=DEFAULT_REPO)
    record = add("record")
    record.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE, help="the previous baseline")
    record.add_argument("--dest", type=Path, required=True)
    record.add_argument("--commit", required=True)
    record.add_argument("--frontends", default="tui,macos", help="the frontends this run drew")
    record.add_argument("--verify-sidecars", action="store_true", help="require the audit export or image for every rendered frame")
    group = add("describe-merge-group")
    group.add_argument("--base", required=True, help="the merge group's base revision")
    group.add_argument("--head-ref", required=True, help="the merge group's gh-readonly-queue head ref")
    group.add_argument("--dest", type=Path, required=True)
    group.add_argument("--repo", default=DEFAULT_REPO)
    args = parser.parse_args(argv)
    args.out = args.out.resolve()
    for name in ("baseline", "dest"):
        if isinstance(getattr(args, name, None), Path):
            setattr(args, name, getattr(args, name).resolve())
    handlers = {"render": cmd_render, "render-macos": cmd_render_macos, "check-frames": cmd_check_frames, "baseline": cmd_baseline, "pinned-baseline": cmd_pinned_baseline, "diff": cmd_diff,
                "page": cmd_page, "record": cmd_record, "comment": cmd_comment,
                "describe-merge-group": cmd_describe_merge_group}
    try:
        return handlers[args.command](args) or 0
    except Failure as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
