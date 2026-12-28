import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_test_sha256 as check


class TestSha256CheckTests(unittest.TestCase):
    def test_current_tests_use_the_revision_hasher(self) -> None:
        self.assertEqual(check.violations(), [])

    def test_copied_hex_format_fails_with_the_fix_in_the_message(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "Tests" / "NeonInkTests" / "ReaderAndHTMLTests.swift"
            source.parent.mkdir(parents=True)
            source.write_text(
                'return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()\n',
                encoding="utf-8",
            )
            found = check.violations(root)
            self.assertEqual(len(found), 1)
            self.assertIn("DocumentRevisionHasher.sha256Hex(data:)", found[0])
            self.assertIn("ReaderAndHTMLTests.swift:1", found[0])

            chained = 'SHA256.hash(data: Data(text.utf8))\n    .map { String(format: "%02x", $0) }.joined()\n'
            source.write_text("let digest = data\nreturn " + chained, encoding="utf-8")
            self.assertEqual(check.violations(root), [
                f"Tests/NeonInkTests/ReaderAndHTMLTests.swift:2: {check.MESSAGE}",
            ])
            source.write_text(
                "let digest = SHA256.hash(data: data)\n"
                'let color = bytes.map { String(format: "%02x", $0) }\n',
                encoding="utf-8",
            )
            self.assertEqual(check.violations(root), [])

    def test_cryptokit_oracle_in_hasher_tests_is_allowed(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = (
                root / "Tests" / "NeonInkTests" / "Changes" / "LibraryReconciliationTests.swift"
            )
            source.parent.mkdir(parents=True)
            source.write_text(
                'let expectedEmpty = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()\n',
                encoding="utf-8",
            )
            self.assertEqual(check.violations(root), [])


if __name__ == "__main__":
    unittest.main()
