"""Focused unit tests for script/check routing, CLI, and SwiftPM exit guards."""

from __future__ import annotations

import contextlib
import importlib.machinery
import importlib.util
import io
import os
import subprocess
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().with_name("check")
spec = importlib.util.spec_from_loader(
    "neonink_check", importlib.machinery.SourceFileLoader("neonink_check", str(SCRIPT))
)
assert spec and spec.loader
check = importlib.util.module_from_spec(spec)
sys.modules["neonink_check"] = check
with patch.object(sys, "path", [str(SCRIPT.parent), *sys.path]):
    spec.loader.exec_module(check)


def fake_popen(lines: list[str], code: int = 0):
    return types.SimpleNamespace(stdout=io.StringIO("".join(lines)), wait=lambda: code)


def expected_swift_cmd(flt: str) -> tuple[str, ...]:
    return (
        "swift", "test", "--jobs", "3", "--force-resolved-versions",
        "-Xswiftc", "-warnings-as-errors", "--filter", flt,
    )


class CheckTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        env = patch.dict(os.environ, {"NEONINK_TOOL_CACHE_DIR": str(self.root / "cache"), "NEONINK_BUILD_JOBS": "3"})
        env.start()
        self.addCleanup(env.stop)
        self._write(
            "Tests/NeonInkTests/ReaderAndHTMLTests.swift", "final class ReaderAndHTMLTests: XCTestCase {}\n"
        )
        self._write(
            "Tests/NeonInkTests/CorpusWalkthroughTests.swift",
            "final class CorpusWalkthroughTests: XCTestCase {}\n",
        )
        self._write(
            "Tests/NeonInkTests/Search/SearchIndexTests.swift",
            "struct SearchIndexTests {\n    @Test func ok() {}\n}\n",
        )
        self._write("Tests/NeonInkTests/MCP/FakeMCPToolHandler.swift", "final class FakeMCPToolHandler {}\n")

    def test_rerun_xctest(self):
        option = "--rerun-xctest"
        suite = "NeonInkTests.ReaderAndHTMLTests"
        bundle = ".build/debug/NeonInkTests.xctest"
        self.assertEqual(self._run([option, suite])[0], 1)
        self._write(bundle + "/Contents/MacOS/NeonInkTests", "")
        for selector in (suite, suite + "/testReader"):
            code, _, _, calls = self._run([option, selector])
            self.assertEqual(code, 0)
            self.assertEqual(calls, [(("xcrun", "xctest", "-XCTest", selector, bundle), self.root)])
        for args in ([option, "../foo"], [option, suite, "reader"], [option, suite, "--filter", "a"]):
            code, _, _, calls = self._run(args)
            self.assertNotEqual(code, 0)
            self.assertFalse(calls)
        self.assertEqual(self._run([option, suite], popen=fake_popen(["Executed 0 tests"]))[0], 1)
        self.assertEqual(self._run([option, suite], popen=fake_popen([], 7))[0], 7)

    def _write(self, rel: str, text: str) -> None:
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")

    def _run(self, argv: list[str], *, git_paths=None, popen=None, run_rc: int = 0):
        calls: list[tuple[tuple[str, ...], Path]] = []
        out, err = io.StringIO(), io.StringIO()

        def stream_command(cmd, cwd, **kwargs):
            calls.append((tuple(cmd), Path(cwd)))
            return popen or fake_popen(["Executed 4 tests, with 0 failures\n"])

        def run_command(cmd, cwd, **kwargs):
            calls.append((tuple(cmd), Path(cwd)))
            return subprocess.CompletedProcess(cmd, run_rc)

        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.object(check, "git_changed_paths", return_value=git_paths))
            stack.enter_context(patch.object(subprocess, "Popen", side_effect=stream_command))
            stack.enter_context(patch.object(subprocess, "run", side_effect=run_command))
            stack.enter_context(contextlib.redirect_stdout(out))
            stack.enter_context(contextlib.redirect_stderr(err))
            code = check.main(argv, root=self.root)
        return code, out.getvalue(), err.getvalue(), calls

    def test_areas_filter_and_cli_errors(self) -> None:
        for area in check.AREAS.keys() - {"smoke", "kit"}:
            code, _, err, calls = self._run([area])
            self.assertEqual((code, calls), (0, [(expected_swift_cmd(check.AREAS[area][0]), self.root)]), err)
        self.assertEqual(
            self._run(["--filter", "UncheckedByParser[Regex"])[3][0][0][-1], "UncheckedByParser[Regex"
        )
        for bad in (["typo"], ["reader", "--filter", "X"], ["--filter", "   "],
                    ["--test-product", "NeonInkTests"]):
            code, _, err, calls = self._run(bad)
            self.assertEqual((code, calls, bool(err.strip())), (2, [], True))

    def test_narrow_build_scope_only_for_one_known_product(self) -> None:
        kit = "Tests/NeonInkKitTests/NativeArticleTests.swift"
        self._write(kit, "final class NativeArticleTests: XCTestCase {}\n")
        core = "Tests/NeonInkTests/Search/SearchIndexTests.swift"
        for argv, paths, product in (
            (["kit"], [], "NeonInkKitTests"),
            (["--filter", "NativeArticleTests", "--test-product", "NeonInkKitTests"], [], "NeonInkKitTests"),
            ([], [kit], "NeonInkKitTests"),
            ([], [core, "Tests/NeonInkTests/ReaderAndHTMLTests.swift"], "NeonInkTests"),
        ):
            cmd = self._run(argv, git_paths=paths)[3][0][0]
            self.assertEqual(cmd[cmd.index("--test-product") + 1], product)
            self.assertNotIn("--skip-build", cmd)
        for argv, paths in (
            ([], [kit, core]),
            ([], [kit, "Sources/NeonInkKit/Research/ExaClient.swift"]),
            (["--filter", "NativeArticleTests"], []),
        ):
            self.assertNotIn("--test-product", self._run(argv, git_paths=paths)[3][0][0])

    def test_swiftpm_output_and_exit_guards(self) -> None:
        zero = fake_popen(
            ["Executed 0 tests, with 0 failures\n", "Test run with 0 tests in 0 suites passed.\n"], 0
        )
        code, _, err, _ = self._run(["--filter", "Missing"], popen=zero)
        self.assertEqual(code, 1)
        self.assertIn("no tests matched", err)
        self.assertEqual(
            self._run(
                ["search"],
                popen=fake_popen(["\x1b[32m✔ Test run with 3 tests in 1 suite passed.\x1b[0m\n"], 0),
            )[0],
            0,
        )
        self.assertEqual(
            self._run(["--filter", "[bad"], popen=fake_popen(["error: invalid regex\n"], 1))[0], 1
        )

    def test_content_only_skips_swift_but_mixed_changes_still_test(self) -> None:
        paths = ["PRODUCT.md", "docs/reader-study.html", "demo/launch", ".agents/skills/demo/cut.py"]
        self.assertEqual(self._run([], git_paths=paths)[3], [(("git", "diff", "--check", "HEAD"), self.root)])
        self.assertEqual(self._run([], git_paths=paths, run_rc=1)[0], 1)
        mixed = paths + ["Sources/NeonInkRendering/HTMLIsolation.swift"]
        self.assertEqual(self._run([], git_paths=mixed)[3][0][0], expected_swift_cmd(check.AREAS["reader"][0]))
        self.assertEqual(self._run([], git_paths=paths + ["Package.swift"])[3][0][0], (str(self.root / "script/test"),))

    def test_bundled_demo_changes_run_full_tests(self) -> None:
        for path in ("demo/FieldNotesResources.swift", "demo/Field Notes/Iceland/Note.md", "demo/Field Notes/Exposure.html"):
            with self.subTest(path=path):
                self.assertEqual(self._run([], git_paths=[path])[3], [((str(self.root / "script/test"),), self.root)])

    def test_smoke_builds_the_app_tests_and_requires_each_journey(self) -> None:
        suites = ("ReaderRenderFreshnessTests", "HumanSaveRescanTests", "M4ReviewAcceptanceTests")
        passed = [f"Test Case '-[NeonInkAppTests.{suite} testExample]' passed (0.1 seconds).\n" for suite in suites]
        summary = ["Executed 3 tests, with 0 failures\n"]
        with patch.dict(os.environ, NEONINK_BUILD_JOBS=""):
            code, _, err, calls = self._run(["smoke"], popen=fake_popen(passed + summary))
        self.assertEqual(code, 0, err)
        self.assertNotIn("--jobs", calls[0][0])
        self.assertFalse((self.root / "cache").exists())
        for argv, paths in (([], []), (["auto"], []), (["smoke"], ["Package.swift"]), ([], ["LICENSE"])):
            code, _, err, calls = self._run(argv, git_paths=paths, popen=fake_popen(passed + summary))
            self.assertEqual(code, 0, err)
            cmd = calls[0][0]
            self.assertEqual(cmd[cmd.index("--test-product") + 1], "NeonInkAppTests")
            self.assertEqual(cmd[-1], rf"NeonInkAppTests\.({'|'.join(suites)})/")
            for suite in suites:
                self.assertRegex(f"NeonInkAppTests.{suite}/testExample", cmd[-1])
            self.assertNotIn("--skip-build", cmd)
        for i, suite in enumerate(suites):
            skipped = [line.replace("passed", "skipped") if i == n else line for n, line in enumerate(passed)]
            code, _, err, _ = self._run(["smoke"], popen=fake_popen(skipped + summary))
            self.assertEqual(code, 1)
            self.assertIn(suite, err)
        self.assertEqual(self._run(["smoke"], popen=fake_popen(passed + summary, 7))[0], 7)
        self.assertNotIn("--test-product", self._run(["reader"])[3][0][0])

    def test_auto_git_routing_and_script_tests(self) -> None:
        calls = self._run(
            [],
            git_paths=[
                "Sources/NeonInkRendering/HTMLIsolation.swift",
                "Tests/NeonInkTests/ReaderAndHTMLTests.swift",
                "Tests/NeonInkTests/CorpusWalkthroughTests.swift",
            ],
        )[3]
        self.assertEqual(calls[0][0][-1], check.AREAS["reader"][0] + "|CorpusWalkthroughTests")
        self.assertIn("HTMLPassageLifecycleTests", calls[0][0][-1])
        for path, expected in (
            ("NeonInkKit/Research/ExaClient.swift", "ExaResearchTests"),
            ("NeonInkKit/Research/NativeArticleExtractor.swift", "NativeArticleTests"),
            ("NeonInk/Views/CollectSheet.swift", "CollectTests"),
            ("NeonInkCore/BearImport/BearZIP.swift", "BearImportTests"),
            ("NeonInk/ObsidianVault.swift", "ObsidianVaultTests"),
            ("NeonInk/AppUpdater.swift", "BetaUpdateSchedulePolicyTests"),
            ("NeonInk/CrashReporting.swift", "CrashReportingTests"),
            ("NeonInkCore/WikiLink.swift", "WikiTests"),
            ("NeonInk/Views/NewNoteNameView.swift", "NewNoteTests"),
            ("NeonInk/ReviewInbox/InboxReadState.swift", "ReviewInboxControllerTests"),
            ("NeonInkKit/WorkspaceSearch.swift", "WorkspaceLibrarySearchTests"),
            ("NeonInk/Views/M4/SharedCommentRecovery.swift", "SharedCommentRecoveryTests"),
            ("NeonInk/AppStore+M4Reconnect.swift", "M4ReplacedRootTests"),
            ("NeonInkCore/Changes/LibraryChangeMonitor.swift", "LibraryChangeMonitorTests"),
            ("NeonInkCore/QuickOpenEngine.swift", "WorkspaceNavigationTests"),
            ("NeonInkCore/ReadingChanges/DocumentDiffEngine.swift", "DocumentDiffEngineTests"),
            ("NeonInk/Views/M2/FullTextSearchView.swift", "SearchIndexTests"),
            ("NeonInk/Views/M2/ReviewInboxView.swift", "ReviewInboxStoreTests"),
            ("NeonInk/Views/ReaderTitleBar.swift", "ReaderToolbarTests"),
            ("NeonInk/Views/M3/AgentClientSetupView.swift", "AgentSettingsLayoutTests"),
            ("NeonInk/Views/ReaderAurora.swift", "ReaderAuroraTests"),
            ("NeonInk/Views/AppearanceSettingsView.swift", "AppearanceSettingsViewTests"),
            ("NeonInkRendering/RenderedReadingAnchors.swift", "ReadingAnchorRemapperTests"),
            ("NeonInkRendering/ThemeModels+AppKit.swift", "ThemeAppKitTests"),
            ("NeonInkRendering/MarkdownDocumentRenderer.swift", "ReaderAndHTMLTests"),
            ("NeonInkCore/ThemeCatalog.swift", "ThemeAndCodecTests"),
            ("NeonInkKit/Editing/MarkdownEditorSession.swift", "EditorDiskAuthorizationTests"),
            ("NeonInk/M4/EditorReadingPosition.swift", "EditorViewModelsAndFormattingTests"),
            ("NeonInkCore/MCP/Writes/MCPWriteService.swift", "HumanIOAndWriteTransactionTests"),
            ("NeonInkKit/AgentDocumentSubmissions.swift", "MCPReviewMetadataAndAutoEnqueueTests"),
            ("NeonInkMCP/HTTP/MCPHTTPRouter.swift", "MCPHTTPRouterTests"),
            ("NeonInkCore/Editing/HumanMarkdownSaveService.swift", "HumanIOAndWriteTransactionTests"),
            ("NeonInkRendering/Editing/LivePreviewTable.swift", "LivePreviewTableTests"),
            ("NeonInkRendering/Editing/LivePreviewMedia.swift", "LivePreviewMediaTests"),
            ("NeonInkRendering/Editing/MarkdownLivePreview.swift", "MarkdownLivePreviewTests"),
            ("NeonInkRendering/RichDocuments/MermaidSnapshotService.swift", "MermaidSnapshotServiceTests"),
            ("NeonInk/Views/RichDocuments/MermaidReaderController.swift", "MermaidReaderIntegrationTests"),
        ):
            selected = self._run([], git_paths=["Sources/" + path])[3][0][0]
            self.assertRegex(expected, selected[-1])
        self.assertEqual(
            self._run([], git_paths=["Tests/NeonInkTests/Search/SearchIndexTests.swift"])[3][0][0][-1],
            "SearchIndexTests",
        )
        self.assertEqual(
            self._run([], git_paths=["script/check", "ROADMAP.md"])[3], [(check.SCRIPT_TEST, self.root)]
        )
        both = ["script/check", "Sources/NeonInkCore/Editing/SourceTextCodec.swift"]
        self.assertEqual(
            [c[0] for c in self._run([], git_paths=both)[3]],
            [check.SCRIPT_TEST, expected_swift_cmd(check.AREAS["editor"][0])],
        )
        self.assertEqual(len(self._run([], git_paths=both, run_rc=1)[3]), 1)

    def test_conservative_fallbacks_to_script_test(self) -> None:
        self._write("Tests/NeonInkTests/WrongNameTests.swift", "final class OtherTests: XCTestCase {}\n")
        self._write(
            "Tests/NeonInkTests/MultiTests.swift",
            "final class MultiTests: XCTestCase {}\nfinal class ExtraTests: XCTestCase {}\n",
        )
        self._write(
            "Tests/NeonInkTests/MultiSTTests.swift",
            "struct MultiSTTests { @Test func a() {} }\nstruct OtherSTTests { @Test func b() {} }\n",
        )
        self._write(
            "Tests/NeonInkTests/MixedTests.swift",
            "final class MixedTests: XCTestCase {}\nstruct OtherTests { @Test func b() {} }\n",
        )
        self._write(
            "Tests/NeonInkTests/QualifiedTests.swift",
            "struct QualifiedTests { @Testing.Test func a() {} }\n@Testing.Test func loose() {}\n",
        )
        self._write("Tests/NeonInkTests/FreeTests.swift", "@Test func loose() {}\n")
        self._write("Tests/NeonInkTests/ExtTests.swift", "extension SearchIndexTests { @Test func x() {} }\n")
        own = "struct GrowingTests {\n    @Test func a() {}\n}\n"
        growing = "Tests/NeonInkTests/GrowingTests.swift"
        self._write(growing, own)
        self.assertEqual(self._run([], git_paths=[growing])[3][0][0][-1], "GrowingTests")
        full = [((str(self.root / "script" / "test"),), self.root)]
        # Each addition alone must make the narrow selection above unsafe.
        for extra in ("struct Other {}\n", "@Test func loose() {}\n", "extension SearchIndexTests {}\n"):
            with self.subTest(extra=extra):
                self._write(growing, own + extra)
                self.assertEqual(self._run([], git_paths=[growing])[3], full)
        for paths in (
            None,
            ["Package.swift"],
            ["Sources/NeonInk/AppStore.swift"],
            # Shared writes need both editor and MCP coverage.
            ["Sources/NeonInkCore/DocumentWrites/PinnedDocumentWriteTransaction.swift"],
            ["Tests/NeonInkTests/DeletedTests.swift"],
            ["Tests/NeonInkTests/MCP/FakeMCPToolHandler.swift"],
            ["Tests/NeonInkTests/WrongNameTests.swift"],
            ["Tests/NeonInkTests/MultiTests.swift"],
            ["Tests/NeonInkTests/MultiSTTests.swift"],
            ["Tests/NeonInkTests/MixedTests.swift"],
            ["Tests/NeonInkTests/QualifiedTests.swift"],
            ["Tests/NeonInkTests/FreeTests.swift"],
            ["Tests/NeonInkTests/ExtTests.swift"],
        ):
            with self.subTest(paths=paths):
                self.assertEqual(self._run([], git_paths=paths)[3], full)

    def test_git_status_parsing_and_help_from_other_cwd(self) -> None:
        raw = " M Sources/a.swift\0A  Tests/NewTests.swift\0D  Tests/OldTests.swift\0?? docs/new note.md\0MM script/check\0"
        expected = [
            "Sources/a.swift",
            "Tests/NewTests.swift",
            "Tests/OldTests.swift",
            "docs/new note.md",
            "script/check",
        ]
        self.assertEqual(check.parse_git_status_z(raw), expected)
        with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 0, raw)) as m:
            self.assertEqual(check.git_changed_paths(self.root), expected)
            self.assertEqual(
                m.call_args.args[0],
                ["git", "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=all"],
            )
        with tempfile.TemporaryDirectory() as other:
            p = subprocess.run(
                [str(SCRIPT), "--help"], cwd=other, capture_output=True, text=True, check=False
            )
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertIn("--filter REGEX", p.stdout)


if __name__ == "__main__":
    unittest.main()
