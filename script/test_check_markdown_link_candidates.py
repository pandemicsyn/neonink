import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_markdown_link_candidates as check


class MarkdownLinkCandidateCheckTests(unittest.TestCase):
    def test_current_sources_use_the_shared_helper(self) -> None:
        self.assertEqual(check.violations(), [])

    def test_copied_fallback_fails_with_the_fix_in_the_message(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Sources" / "NeonInkCore" / "LibraryFileSystem.swift"
            source.parent.mkdir(parents=True)
            source.write_text(
                'return [candidate, candidate.appendingPathExtension("md"), '
                'candidate.appendingPathExtension("markdown")]\n',
                encoding="utf-8",
            )
            found = check.violations(root)
            self.assertEqual(len(found), 1)
            self.assertIn("LibraryFileSystem.markdownLinkCandidates(for:)", found[0])
            self.assertIn("LibraryFileSystem.swift:1", found[0])

    def test_multiline_copied_fallback_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Sources" / "NeonInkCore" / "SearchRecordExtractor.swift"
            source.parent.mkdir(parents=True)
            source.write_text(
                "options = [\n"
                "    candidate,\n"
                '    candidate.appendingPathExtension("md"),\n'
                '    candidate.appendingPathExtension("markdown")\n'
                "]\n",
                encoding="utf-8",
            )
            found = check.violations(root)
            self.assertEqual(len(found), 1)
            self.assertIn("SearchRecordExtractor.swift:3", found[0])

    def test_single_export_url_passes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Sources" / "Export.swift"
            source.parent.mkdir(parents=True)
            source.write_text(
                'let output = destination.appendingPathExtension("md")\n',
                encoding="utf-8",
            )
            self.assertEqual(check.violations(root), [])


if __name__ == "__main__":
    unittest.main()
