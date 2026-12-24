import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_markdown_extensions as check


class MarkdownExtensionCheckTests(unittest.TestCase):
    def test_current_sources_use_document_format(self) -> None:
        self.assertEqual(check.violations(), [])

    def test_hardcoded_membership_list_fails_with_the_fix_in_the_message(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Sources" / "NeonInkCore" / "BearImport.swift"
            source.parent.mkdir(parents=True)
            source.write_text(
                'static func isMarkdown(_ path: String) -> Bool {\n'
                '    ["md", "markdown"].contains((path as NSString).pathExtension.lowercased())\n'
                "}\n",
                encoding="utf-8",
            )
            found = check.violations(root)
            self.assertEqual(len(found), 1)
            self.assertIn("DocumentFormat.from(fileExtension:)", found[0])
            self.assertIn("BearImport.swift:2", found[0])


if __name__ == "__main__":
    unittest.main()
