"""Unit fixtures for evidence accounting, not screenshots or visual approval."""

import argparse
import importlib.util
import json
import hashlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[2] / "scripts/chrome_preview_evidence.py"
SPEC = importlib.util.spec_from_file_location("chrome_preview_evidence", SCRIPT)
evidence = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(evidence)


class ChromePreviewEvidenceTest(unittest.TestCase):
    def test_registry_inventory_uses_the_view_switch_not_unrelated_cases(self):
        with tempfile.TemporaryDirectory() as directory:
            registry = Path(directory) / "PreviewRegistry.swift"
            registry.write_text('''
                static func view(named name: String) -> some View {
                    switch name {
                    case "RowView": row()
                    case "PanelView": panel()
                    default: error()
                    }
                }
                func anotherSwitch() { switch x { case "NotAPreview": break } }
            ''')
            self.assertEqual(evidence.registry_names(registry), ["RowView", "PanelView"])

    @staticmethod
    def capture_host(readiness, transport):
        return f"""
final class PreviewHostDelegate {{
    private func captureAndExitAsync() {{ {readiness} }}
    private func captureSettledPNG() {{ {transport} }}
    private func captureWindowPNG() {{ {transport} }}
    private func encodePNG() {{ {transport} }}
    private func assertBitmapDimensions() {{ {transport} }}
    private func assertCGImageDimensions() {{ {transport} }}
    private nonisolated static func captureRenderedWindow() {{ {transport} }}
}}
"""

    def test_base_supplement_preserves_existing_views_and_uses_identical_new_fixtures(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            before, after = root / "before", root / "after"
            registry = (
                "    static func view(named name: String) -> some View {\n"
                "        switch name {\n"
                '        case "ExistingView": existing()\n'
                "        default: error()\n"
                "        }\n"
                "    }\n"
            )
            policy = (
                "    static func size(named name: String) -> CGSize {\n"
                "        switch name {\n"
                '        case "ExistingView": existingSize\n'
                "        default: defaultSize\n"
                "        }\n"
                "    }\n"
            )
            before_capture = self.capture_host("legacyReadiness()", "legacyTransport()")
            after_capture = self.capture_host(
                "guard editor.agentPromptPlacement != nil else { fail() }", "sharedTransport()")
            for checkout in [before, after]:
                sources = checkout / "macos/Sources"
                (sources / "Views").mkdir(parents=True)
                (sources / "PreviewRegistry.swift").write_text(registry)
                (sources / "PreviewSnapshotPolicy.swift").write_text(policy)
                (sources / "PreviewHostApp.swift").write_text(before_capture if checkout == before else after_capture)
                (sources / "Views/ExistingView.swift").write_text(f"production view from {checkout.name}")
                project = "".join(
                    f'  {target}:\n    sources:\n      - path: Sources\n        excludes:\n          - "PreviewRegistry.swift"\n'
                    for target in ["Minga", "MingaTests", "NativeRenderPerformance"]
                )
                project += '  PreviewHost:\n    sources:\n      - path: Sources\n'
                (checkout / "macos/project.yml").write_text(project)
            cases = (
                "        // BEGIN chrome migration preview cases\n"
                '        case "AddedView": added()\n'
                "        // END chrome migration preview cases\n"
            )
            sizes = (
                "        // BEGIN chrome migration preview sizes\n"
                '        case "AddedView": addedSize\n'
                "        // END chrome migration preview sizes\n"
            )
            after_sources = after / "macos/Sources"
            (after_sources / "PreviewRegistry.swift").write_text(
                registry.replace("        default:", cases + "        default:")
            )
            (after_sources / "PreviewSnapshotPolicy.swift").write_text(
                policy.replace("        default:", sizes + "        default:")
            )
            fixture_name = "PreviewRegistry+ChromeMigration.swift"
            fixture = "identical fixture construction for both revisions"
            (after_sources / fixture_name).write_text(fixture)
            args = argparse.Namespace(before_root=before, after_root=after, output=root / "supplement.json")
            with patch.object(evidence, "revision", side_effect=["base-sha", "head-sha"]):
                evidence.prepare_base(args)
            before_sources = before / "macos/Sources"
            self.assertEqual(
                (before_sources / "Views/ExistingView.swift").read_text(), "production view from before"
            )
            self.assertEqual(
                evidence.registry_names(before_sources / "PreviewRegistry.swift"), ["ExistingView", "AddedView"]
            )
            self.assertIn('case "ExistingView": existing()', (before_sources / "PreviewRegistry.swift").read_text())
            self.assertIn(sizes, (before_sources / "PreviewSnapshotPolicy.swift").read_text())
            prepared_project = (before / "macos/project.yml").read_text()
            self.assertEqual(prepared_project.count('- "PreviewRegistry+*.swift"'), 3)
            self.assertEqual(prepared_project.split("  PreviewHost:")[1], project.split("  PreviewHost:")[1])
            manifest = json.loads(args.output.read_text())
            self.assertEqual(manifest["originalBaseNames"], ["ExistingView"])
            self.assertEqual(manifest["comparisonNames"], ["ExistingView", "AddedView"])
            prepared_capture = (before_sources / "PreviewHostApp.swift").read_text()
            self.assertIn("legacyReadiness()", prepared_capture)
            self.assertNotIn("agentPromptPlacement", prepared_capture)
            self.assertNotIn("legacyTransport()", prepared_capture)
            self.assertEqual((after_sources / "PreviewHostApp.swift").read_text(), after_capture)
            capture_changes = [change for change in manifest["fixtureChanges"]
                               if change["path"] == "macos/Sources/PreviewHostApp.swift"]
            installed = next(change for change in capture_changes if "member" not in change)
            self.assertEqual(installed["originalSha256"], hashlib.sha256(before_capture.encode()).hexdigest())
            self.assertEqual(installed["sha256"], hashlib.sha256(prepared_capture.encode()).hexdigest())
            members = [change for change in capture_changes if "member" in change]
            self.assertEqual(len(members), 6)
            for member in members:
                start, end = evidence.swift_fixture_member(after_capture, member["member"])
                shared = after_capture[start:end]
                self.assertIn(shared, prepared_capture)
                self.assertEqual(member["sha256"], hashlib.sha256(shared.encode()).hexdigest())
            # Preparing an already supplemented base must not duplicate registry cases.
            with patch.object(evidence, "revision", side_effect=["base-sha", "head-sha"]):
                evidence.prepare_base(args)
            self.assertEqual(
                evidence.registry_names(before_sources / "PreviewRegistry.swift"), ["ExistingView", "AddedView"]
            )
            self.assertEqual((before / "macos/project.yml").read_text(), prepared_project)
            self.assertEqual((before_sources / "PreviewHostApp.swift").read_text(), prepared_capture)
            args.before_root = after
            with self.assertRaises(ValueError):
                evidence.prepare_base(args)

    def test_capture_transport_requires_unique_members_on_both_revisions(self):
        source = self.capture_host("revisionReadiness()", "sharedTransport()")
        start, end = evidence.swift_fixture_member(source, "private nonisolated static func captureRenderedWindow(")
        malformed_sources = [source[:start] + source[end:], source + source[start:end]]
        for malformed in malformed_sources:
            for before, after in [(malformed, source), (source, malformed)]:
                with self.subTest(before=before, after=after):
                    with self.assertRaisesRegex(ValueError, "expected one preview fixture member"):
                        evidence.shared_capture_transport(before, after)

    def test_shared_fixture_preserves_base_startup_and_wire_requirements(self):
        def registry(fixture, reports_ready):
            readiness = "        appState.hasReceivedFirstFrame = true\n" if reports_ready else ""
            return (
                "enum PreviewRegistry {\n"
                "    private(set) static var captureAppState: AppState?\n"
                "    static func productionPreviewAppState() {\n"
                "        let appState = AppState()\n"
                f"{readiness}"
                f"        {fixture}()\n"
                "    }\n"
                "    static func previewEditorNSView() {}\n"
                "    static func previewThemeSlots() {}\n"
                "    static func previewFailureView() {}\n"
                "    static func commitPreviewEditorFrame() {}\n"
                "}\n"
            )

        def fixtures(hint, message):
            return (
                "public enum PreviewFixtures {\n"
                "    static var themeSlots: [Int] { [] }\n"
                "    static func applyPreviewTheme() {}\n"
                "    static func statusBarUpdate() -> StatusBarUpdate {\n"
                "        return StatusBarUpdate(\n"
                f'            message: "{message}",\n'
                f"{hint}"
                "            backgroundSubagentCount: 0\n"
                "        )\n"
                "    }\n"
                "}\n"
            )

        legacy_hint = '            diagnosticHint: "",\n'
        for base_requires_ready, head_reports_ready in [(True, False), (False, True)]:
            for hint in ("", legacy_hint):
                with self.subTest(base_requires_ready=base_requires_ready, hint=bool(hint)):
                    prepared, prepared_fixtures, _ = evidence.shared_capture_support(
                        registry("oldFixture", base_requires_ready),
                        registry("newFixture", head_reports_ready),
                        fixtures(hint, "previous"),
                        fixtures("", "shared"),
                    )
                    self.assertEqual(prepared, registry("newFixture", base_requires_ready))
                    self.assertEqual(prepared_fixtures, fixtures(hint, "shared"))
                    again = evidence.shared_capture_support(prepared, registry("newFixture", head_reports_ready),
                                                            prepared_fixtures, fixtures("", "shared"))
                    self.assertEqual(again[:2], (prepared, prepared_fixtures))

    def test_shared_editor_fixture_keeps_the_base_path_bar_and_editor_frame_signature(self):
        tab_bar = "        PreviewFixtures.populateTabBar(appState.gui.tabBarState)\n"
        crumb = '        appState.gui.breadcrumbState.update(segments: ["lib", "editor.ex"])\n'

        def registry(app_state_body, frame_signature, frame_call):
            return (
                "enum PreviewRegistry {\n"
                "    private(set) static var captureAppState: AppState?\n"
                "    static func productionPreviewAppState() {\n"
                "        let appState = AppState()\n"
                f"{tab_bar}{app_state_body}"
                "    }\n"
                "    static func previewEditorNSView() {\n"
                f"        populateEditorFrame({frame_call})\n"
                "    }\n"
                f"    private static func populateEditorFrame({frame_signature}) {{}}\n"
                "    static func previewThemeSlots() {}\n"
                "    static func previewFailureView() {}\n"
                "    static func commitPreviewEditorFrame() {}\n"
                "}\n"
            )

        fixtures = (
            "public enum PreviewFixtures {\n"
            "    static var themeSlots: [Int] { [] }\n"
            "    static func applyPreviewTheme() {}\n"
            "    static func statusBarUpdate() {}\n"
            "}\n"
        )
        base = registry(crumb, "dispatcher: CommandDispatcher, guiState: GUIState", "guiState: appState.gui")
        proposal = registry("", "dispatcher: CommandDispatcher, guiState: GUIState, showsFileTitle: Bool",
                            "guiState: appState.gui, showsFileTitle: showsFileTitle")
        prepared, _, _ = evidence.shared_capture_support(base, proposal, fixtures, fixtures)
        self.assertEqual(prepared, base)
        unchanged, _, _ = evidence.shared_capture_support(proposal, proposal, fixtures, fixtures)
        self.assertEqual(unchanged, proposal)

    def test_shared_theme_fixture_uses_base_slot_names_and_keeps_retired_slots(self):
        before_slots = {"GUI_COLOR_EDITOR_BG": 0x01, "GUI_COLOR_BREADCRUMB_BG": 0x27, "GUI_COLOR_BREADCRUMB_FG": 0x28}
        after_slots = {"GUI_COLOR_EDITOR_BG": 0x01, "GUI_COLOR_SURFACE_ALT": 0x27}
        original = (
            "    static var themeSlots: [Int] {\n"
            "        let colors: [UInt8: UInt32] = [\n"
            "            GUI_COLOR_EDITOR_BG: 0x111111, GUI_COLOR_BREADCRUMB_BG: 0x222222,\n"
            "            GUI_COLOR_BREADCRUMB_FG: 0x333333,\n"
            "        ]\n"
            "    }\n"
        )
        proposal = (
            "    static var themeSlots: [Int] {\n"
            "        let colors: [UInt8: UInt32] = [\n"
            "            GUI_COLOR_EDITOR_BG: 0x282C34, GUI_COLOR_SURFACE_ALT: 0x23272E,\n"
            "        ]\n"
            "    }\n"
        )
        prepared = evidence.revision_local_color_slots(proposal, original, before_slots, after_slots)
        self.assertEqual(prepared, (
            "    static var themeSlots: [Int] {\n"
            "        let colors: [UInt8: UInt32] = [\n"
            "            GUI_COLOR_BREADCRUMB_FG: 0x333333,\n"
            "            GUI_COLOR_EDITOR_BG: 0x282C34, GUI_COLOR_BREADCRUMB_BG: 0x23272E,\n"
            "        ]\n"
            "    }\n"
        ))
        self.assertEqual(evidence.revision_local_color_slots(proposal, original, after_slots, after_slots), proposal)
        with self.assertRaises(ValueError):
            evidence.revision_local_color_slots(proposal, original, {"GUI_COLOR_EDITOR_BG": 0x01}, after_slots)

    def test_capture_support_missing_fixture_fails_before_mutating_base(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            before, after = root / "before", root / "after"
            registry = (
                "enum PreviewRegistry {\n"
                "    private(set) static var captureAppState: AppState?\n"
                "    static func view(named name: String) -> some View {\n"
                "        switch name {\n"
                '        case "ExistingView": existing()\n'
                "        default: error()\n"
                "        }\n"
                "    }\n"
                "}\n"
            )
            for checkout in (before, after):
                sources = checkout / "macos/Sources"
                sources.mkdir(parents=True)
                (sources / "PreviewRegistry.swift").write_text(registry)
                (sources / "PreviewSnapshotPolicy.swift").write_text("unmodified capture policy")
            base_file = before / "macos/Sources/PreviewRegistry.swift"
            original = hashlib.sha256(base_file.read_bytes()).hexdigest()
            receipt = root / "supplement.json"
            args = argparse.Namespace(before_root=before, after_root=after, output=receipt)
            with self.assertRaises(FileNotFoundError):
                evidence.prepare_base(args)
            self.assertEqual(hashlib.sha256(base_file.read_bytes()).hexdigest(), original)
            self.assertFalse(receipt.exists())

    def test_pixel_manifest_distinguishes_equal_metadata_from_changed_pixels(self):
        from PIL import Image, PngImagePlugin

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for revision in ["before", "after"]:
                registry = root / revision / "macos/Sources/PreviewRegistry.swift"
                registry.parent.mkdir(parents=True)
                registry.write_text('''
                    static func view(named name: String) -> some View {
                        switch name {
                        case "SameView": same()
                        case "ChangedView": changed()
                        default: error()
                        }
                    }
                ''')
                captures = root / revision / "captures"
                captures.mkdir()
                image = Image.new("RGBA", (4, 4), (20, 30, 40, 255))
                metadata = PngImagePlugin.PngInfo()
                metadata.add_text("revision", revision)
                image.save(captures / "SameView.png", pnginfo=metadata)
                if revision == "after":
                    image.putpixel((2, 1), (21, 30, 40, 255))
                image.save(captures / "ChangedView.png")
            inventory = root / "inventory.json"
            inventory.write_text(json.dumps({"snaps": [], "unpreviewedViews": [], "derivedValues": []}))
            args = argparse.Namespace(
                before=root / "before/captures", after=root / "after/captures",
                before_root=root / "before", after_root=root / "after",
                inventory=inventory, output=root / "evidence",
            )
            with patch.object(evidence, "revision", side_effect=["base-sha", "head-sha"]):
                evidence.compare(args)
            manifest = json.loads((args.output / "pixel-change-manifest.json").read_text())
            self.assertEqual(manifest["pixelIdenticalViews"], ["SameView"])
            self.assertEqual(manifest["changedViews"], ["ChangedView"])
            self.assertEqual(manifest["unexpectedPixelChanges"], ["ChangedView"])
            changed = next(view for view in manifest["views"] if view["view"] == "ChangedView")
            self.assertEqual(changed["changedPixels"], 1)
            self.assertEqual(changed["differenceBounds"], [2, 1, 3, 2])
            self.assertTrue((args.output / "contact-sheet-01.png").is_file())
            (args.before / "SameView.png").unlink()
            with self.assertRaises(FileNotFoundError):
                evidence.compare(args)


if __name__ == "__main__":
    unittest.main()
