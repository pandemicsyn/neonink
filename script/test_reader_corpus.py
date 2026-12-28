import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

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

    def test_fingerprint_matches_validate_and_detects_altered_png_or_symlink(self):
        expected_fp = corpus.validate(self.root)
        self.assertEqual(corpus.fingerprint(self.root), expected_fp)
        (self.root / "Ridge" / ".DS_Store").touch()
        self.assertEqual(corpus.fingerprint(self.root), expected_fp)

        flag = self.root / "Harbor" / "assets" / "flag.png"
        flag.write_bytes(flag.read_bytes() + b"\x00")
        with self.assertRaisesRegex(ValueError, "Changed file"):
            corpus.validate(self.root)
        self.assertNotEqual(corpus.fingerprint(self.root), expected_fp)

        (self.root / "Ridge" / "loop").symlink_to(self.root / "Harbor")
        with self.assertRaisesRegex(ValueError, "symlink"):
            corpus.fingerprint(self.root)

    def test_relative_default_output_from_fresh_root_preserves_no_follow(self):
        orig_cwd = Path.cwd()
        with tempfile.TemporaryDirectory() as tmp:
            fresh = Path(tmp) / "fresh-repo"
            fresh.mkdir()
            default_out = fresh / ".build" / "reader-corpus"
            try:
                os.chdir(fresh)
                with mock.patch.object(corpus, "DEFAULT_OUTPUT", default_out):
                    corpus.generate(Path(".build/reader-corpus"))
                    self.assertEqual(corpus.validate(Path(".build/reader-corpus")), corpus.validate(self.root))
            finally:
                os.chdir(orig_cwd)

        with tempfile.TemporaryDirectory() as tmp:
            fresh = Path(tmp) / "linked-parent"
            outside = Path(tmp) / "outside"
            fresh.mkdir()
            outside.mkdir()
            (fresh / ".build").symlink_to(outside, target_is_directory=True)
            default_out = fresh / ".build" / "reader-corpus"
            try:
                os.chdir(fresh)
                with mock.patch.object(corpus, "DEFAULT_OUTPUT", default_out):
                    for target in (Path(".build/reader-corpus"), default_out):
                        with self.assertRaisesRegex(ValueError, "real directory"):
                            corpus.generate(target)
            finally:
                os.chdir(orig_cwd)
            self.assertFalse((outside / "reader-corpus").exists())

        with tempfile.TemporaryDirectory() as tmp:
            fresh = Path(tmp) / "linked-target"
            fresh.mkdir()
            default_out = fresh / ".build" / "reader-corpus"
            (fresh / "alias").symlink_to(default_out)
            (fresh / "sub").symlink_to(fresh, target_is_directory=True)
            (fresh / "child").mkdir()
            (fresh / "nested").symlink_to(fresh / "child", target_is_directory=True)
            try:
                os.chdir(fresh)
                with mock.patch.object(corpus, "DEFAULT_OUTPUT", default_out):
                    with self.assertRaises(FileExistsError):
                        corpus.generate(Path("alias"))
                    # The second path reaches the default directory once the link resolves.
                    for target in ("sub/../.build/reader-corpus", "nested/../.build/reader-corpus"):
                        with self.assertRaises(FileNotFoundError):
                            corpus.generate(Path(target))
            finally:
                os.chdir(orig_cwd)
            self.assertFalse((fresh / ".build").exists())
