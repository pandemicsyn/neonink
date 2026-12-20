import tempfile
import unittest
from pathlib import Path

if __package__:
    from . import reader_corpus as corpus
else:
    import reader_corpus as corpus


class ReaderCorpusTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name) / "Example library pair"
        corpus.generate(self.root)

    def test_same_workload_at_different_paths_and_parser_limits(self):
        other = self.root.with_name("Copy")
        corpus.generate(other)
        self.assertEqual(corpus.validate(self.root), corpus.validate(other))
        self.assertEqual((self.root / "LICENSE").read_bytes(), (corpus.REPO / "LICENSE").read_bytes())
        for size in (1048576, 1048577, 2097152, 2097153):
            archive = self.root / "Harbor" / "archive" / f"{size}.md"
            self.assertEqual(archive.stat().st_size, size)
            self.assertTrue(archive.read_text().endswith(f"## End of survey {size}\n"))

    def test_does_not_overwrite_or_repair_changed_files(self):
        guide = self.root / "Ridge" / "survey" / "Guide.md"
        guide.write_bytes(b"User edits")
        with self.assertRaises(FileExistsError):
            corpus.generate(self.root)
        with self.assertRaisesRegex(ValueError, "Changed file"):
            corpus.validate(self.root)
        self.assertEqual(guide.read_bytes(), b"User edits")

    def test_rejects_linked_output_and_nested_symlinks(self):
        alias = self.root.with_name("Alias")
        alias.symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(FileExistsError):
            corpus.generate(alias)
        with self.assertRaises(ValueError):
            corpus.validate(alias)
        (self.root / "Ridge" / "unexpected").symlink_to(self.root / "Harbor")
        with self.assertRaisesRegex(ValueError, "symlink"):
            corpus.validate(self.root)

    def test_finder_metadata_is_ignored_but_unexpected_files_are_not(self):
        (self.root / "Ridge" / ".DS_Store").touch()
        corpus.validate(self.root)
        (self.root / "Ridge" / "other.md").touch()
        with self.assertRaisesRegex(ValueError, "unexpected files"):
            corpus.validate(self.root)
