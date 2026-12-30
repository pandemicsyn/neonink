"""Unit and integration tests for script/pre-commit and .githooks/pre-commit."""

from __future__ import annotations

import contextlib
import importlib.machinery
import importlib.util
import io
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
SCRIPT = SCRIPT_DIR / "pre-commit"

spec = importlib.util.spec_from_loader(
    "neonink_pre_commit",
    importlib.machinery.SourceFileLoader("neonink_pre_commit", str(SCRIPT)),
)
assert spec and spec.loader
pre_commit = importlib.util.module_from_spec(spec)
sys.modules["neonink_pre_commit"] = pre_commit
spec.loader.exec_module(pre_commit)


def entry(path: str, status: str = "M", new_mode: str = "100644") -> pre_commit.StagedEntry:
    if status == "D":
        new_mode = "000000"
    return pre_commit.StagedEntry(status=status, new_mode=new_mode, path=path)


class PreCommitPlanTests(unittest.TestCase):
    def test_parse_git_diff_raw_z(self) -> None:
        raw = (
            ":100644 100644 aaa bbb M\0Sources/Neon Ink/File.swift\0"
            ":000000 100755 000 ccc A\0script/setup-hooks\0"
            ":100644 000000 ddd 000 D\0Tests/OldTests.swift\0"
            ":000000 120000 000 eee A\0Sources/Link.swift\0"
        )
        self.assertEqual(
            pre_commit.parse_git_diff_raw_z(raw),
            [
                entry("Sources/Neon Ink/File.swift", "M", "100644"),
                entry("script/setup-hooks", "A", "100755"),
                entry("Tests/OldTests.swift", "D", "000000"),
                entry("Sources/Link.swift", "A", "120000"),
            ],
        )

    def test_non_code_changes_skip_everything(self) -> None:
        for paths in (
            [],
            ["README.md", "ROADMAP.md", "AGENTS.md"],
            ["docs/install.md", "demo/script.txt", ".agents/skills/neon-ink-demo/SKILL.md"],
            [".agents/skills/neon-ink-audit/scripts/receiver.swift", "docs/sample.swift", "demo/sample.swift"],
            ["site/src/pages/index.astro", ".github/workflows/ci.yml", "script/README.md"],
        ):
            plan = pre_commit.plan_for_entries([entry(p) for p in paths])
            self.assertTrue(plan.is_empty, f"expected empty plan for {paths}, got {plan}")

    def test_bundled_demo_changes_run_app_checks(self) -> None:
        source = "demo/FieldNotesResources.swift"
        for change, lint in (
            (entry(source), (source,)),
            (entry(source, status="D"), ()),
            (entry("demo/Field Notes/Iceland/Note.md"), ()),
            (entry("demo/Field Notes/Exposure.html", status="D"), ()),
        ):
            with self.subTest(change=change):
                plan = pre_commit.plan_for_entries([change])
                self.assertEqual(plan.format_files, lint)
                self.assertTrue(plan.run_swift_test)
                self.assertFalse(plan.run_portability_test)
                self.assertFalse(plan.run_script_tests)

    def test_swift_and_resource_routing(self) -> None:
        # App Swift source -> format staged file + swift test (not portability)
        p1 = pre_commit.plan_for_entries([entry("Sources/NeonInk/AppStore.swift")])
        self.assertEqual(
            (p1.format_full, p1.format_files, p1.run_swift_test, p1.run_script_tests, p1.run_portability_test),
            (False, ("Sources/NeonInk/AppStore.swift",), True, False, False),
        )

        # Portable target source -> format + swift test + portability check
        for portable in (
            "Sources/NeonInkDocuments/Doc.swift",
            "Sources/NeonInkCore/ThemeCatalog.swift",
            "Sources/NeonInkKit/Session.swift",
        ):
            p = pre_commit.plan_for_entries([entry(portable)])
            self.assertTrue(p.run_swift_test)
            self.assertTrue(p.run_portability_test)
            self.assertFalse(p.run_script_tests)

        # Bundled non-Swift resource in Sources/ -> swift test only (no format)
        p_res = pre_commit.plan_for_entries([entry("Sources/NeonInk/AppIcons/Aurora.icns")])
        self.assertEqual(
            (p_res.format_full, p_res.format_files, p_res.run_swift_test, p_res.run_script_tests),
            (False, (), True, False),
        )

        # Deleted Swift test -> swift test only (no format on deleted file)
        p_del = pre_commit.plan_for_entries([entry("Tests/NeonInkTests/OldTests.swift", status="D")])
        self.assertEqual(
            (p_del.format_full, p_del.format_files, p_del.run_swift_test, p_del.run_script_tests),
            (False, (), True, False),
        )

        # Package.swift -> format + swift test + full script tests (which include portability)
        p_pkg = pre_commit.plan_for_entries([entry("Package.swift")])
        self.assertEqual(
            (
                p_pkg.format_full,
                p_pkg.format_files,
                p_pkg.run_swift_test,
                p_pkg.run_script_tests,
                p_pkg.run_portability_test,
            ),
            (False, ("Package.swift",), True, True, False),
        )

    def test_scripts_experiments_and_format_config_routing(self) -> None:
        # Script / hook / installer changes -> script tests only
        for path in ("script/check", ".githooks/pre-commit", "installer/layout.py"):
            p = pre_commit.plan_for_entries([entry(path)])
            self.assertEqual(
                (p.format_full, p.format_files, p.run_swift_test, p.run_script_tests),
                (False, (), False, True),
            )

        # Swift helper under script/ -> format + script tests (not main swift test)
        p_imp = pre_commit.plan_for_entries([entry("script/Imports.swift")])
        self.assertEqual(
            (p_imp.format_full, p_imp.format_files, p_imp.run_swift_test, p_imp.run_script_tests),
            (False, ("script/Imports.swift",), False, True),
        )

        # Experiments Swift file -> format only (matches .swiftformat & Linux CI)
        p_exp = pre_commit.plan_for_entries([entry("experiments/live-preview/Editor.swift")])
        self.assertEqual(
            (p_exp.format_full, p_exp.format_files, p_exp.run_swift_test, p_exp.run_script_tests),
            (False, ("experiments/live-preview/Editor.swift",), False, False),
        )

        # .swiftformat -> full format check, no swift build/tests
        p_cfg = pre_commit.plan_for_entries([entry(".swiftformat")])
        self.assertEqual(
            (p_cfg.format_full, p_cfg.format_files, p_cfg.run_swift_test, p_cfg.swiftformat_config_changed),
            (True, (), False, True),
        )

        # script/format.sh -> full format check + script tests
        p_fmt = pre_commit.plan_for_entries([entry("script/format.sh")])
        self.assertEqual(
            (p_fmt.format_full, p_fmt.format_files, p_fmt.run_swift_test, p_fmt.run_script_tests),
            (True, (), False, True),
        )

        # Symlink or excluded site/ .swift is ignored by formatter
        p_sym = pre_commit.plan_for_entries(
            [
                entry("Sources/Link.swift", new_mode="120000"),
                entry("site/Example.swift"),
            ]
        )
        self.assertEqual(p_sym.format_files, ())


class PreCommitRunnerTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def _run_main(
        self,
        entries: list[pre_commit.StagedEntry],
        *,
        argv: list[str] | None = None,
        unstaged: list[str] | None = None,
        platform: str = "darwin",
        env_extra: dict[str, str] | None = None,
        format_rc: int = 0,
        cmd_rcs: dict[str, int] | None = None,
    ):
        calls: list[tuple[str, ...]] = []
        out, err = io.StringIO(), io.StringIO()
        cmd_rcs = cmd_rcs or {}

        def fake_run(cmd, cwd=None, **kwargs):
            cmd_t = tuple(cmd)
            calls.append(cmd_t)
            if cmd_t[:2] == ("git", "show"):
                return subprocess.CompletedProcess(cmd, 0, stdout=b"let x = 1\n", stderr=b"")
            if len(cmd_t) >= 2 and cmd_t[1] == "stdin":
                stderr = b"Sources/A.swift:1:1: error: (spaceAroundOperators)\n" if format_rc else b""
                return subprocess.CompletedProcess(cmd, format_rc, stdout=b"", stderr=stderr)
            for needle, rc in cmd_rcs.items():
                if any(needle in part for part in cmd_t):
                    return subprocess.CompletedProcess(cmd, rc)
            return subprocess.CompletedProcess(cmd, 0)

        env = {k: v for k, v in os.environ.items() if k not in ("NEONINK_SKIP_PRE_COMMIT", "NEONINK_VERIFY_COMMIT")}
        if env_extra:
            env.update(env_extra)

        with contextlib.ExitStack() as stack:
            stack.enter_context(patch.dict(os.environ, env, clear=True))
            stack.enter_context(patch.object(pre_commit, "git_staged_entries", return_value=entries))
            stack.enter_context(patch.object(pre_commit, "git_unstaged_paths", return_value=unstaged or []))
            stack.enter_context(patch.object(subprocess, "run", side_effect=fake_run))
            stack.enter_context(contextlib.redirect_stdout(out))
            stack.enter_context(contextlib.redirect_stderr(err))
            rc = pre_commit.main(argv or [], root=self.root, platform=platform)
        return rc, out.getvalue(), err.getvalue(), calls

    def test_skip_env_and_dry_run(self) -> None:
        rc, out, _, calls = self._run_main(
            [entry("Sources/NeonInk/AppStore.swift")],
            env_extra={"NEONINK_SKIP_PRE_COMMIT": "1"},
        )
        self.assertEqual((rc, calls), (0, []))
        self.assertIn("skipped", out)

        rc2, out2, _, calls2 = self._run_main(
            [entry("Sources/NeonInkCore/ThemeCatalog.swift")],
            argv=["--dry-run"],
        )
        self.assertEqual((rc2, calls2), (0, []))
        self.assertIn("plan: format (1 staged Swift file(s))", out2)
        self.assertIn("plan: build & test (script/test)", out2)
        self.assertIn("plan: portability check", out2)

    def test_format_failure_stops_before_build_and_tests(self) -> None:
        rc, _, err, calls = self._run_main(
            [entry("Sources/NeonInk/AppStore.swift")],
            format_rc=1,
        )
        self.assertEqual(rc, 1)
        self.assertIn("script/format.sh", err)
        self.assertFalse(any("script/test" in " ".join(c) for c in calls))

    def test_swift_core_change_runs_format_test_and_portability(self) -> None:
        rc, out, _, calls = self._run_main(
            [entry("Sources/NeonInkCore/ThemeCatalog.swift")],
            unstaged=["Sources/NeonInk/Other.swift"],
        )
        self.assertEqual(rc, 0)
        self.assertIn("unstaged edits exist", out)
        self.assertEqual(
            calls,
            [
                ("git", "show", ":Sources/NeonInkCore/ThemeCatalog.swift"),
                (
                    str(self.root / "script" / "format.sh"),
                    "stdin",
                    "--stdinpath",
                    "Sources/NeonInkCore/ThemeCatalog.swift",
                    "--config",
                    ".swiftformat",
                    "--lint",
                ),
                (str(self.root / "script" / "test"),),
                ("python3", "-B", "-m", "unittest", "script/test_portability.py"),
            ],
        )

    def test_script_only_runs_tests_without_resolving_the_app(self) -> None:
        rc, _, _, calls = self._run_main([entry("script/check")])
        self.assertEqual(rc, 0)
        self.assertEqual(calls, [("python3", "-B", "-m", "unittest", "discover", "-s", "script")])

    def test_non_macos_runs_format_and_skips_macos_tests(self) -> None:
        rc, out, _, calls = self._run_main(
            [entry("Sources/NeonInk/AppStore.swift")],
            platform="linux",
        )
        self.assertEqual(rc, 0)
        self.assertIn("skipping macOS build/test checks on linux", out)
        self.assertEqual(len(calls), 2)

    def test_swiftformat_config_failure_hints_no_verify(self) -> None:
        rc, _, err, _ = self._run_main(
            [entry(".swiftformat")],
            cmd_rcs={"format.sh": 1},
        )
        self.assertEqual(rc, 1)
        self.assertIn("--no-verify", err)

    def test_child_commands_strip_git_hook_env_vars(self) -> None:
        seen_envs: list[dict[str, str]] = []

        def fake_run(cmd, cwd=None, env=None, **kwargs):
            seen_envs.append(dict(env or {}))
            return subprocess.CompletedProcess(cmd, 0)

        with contextlib.ExitStack() as stack:
            stack.enter_context(
                patch.dict(
                    os.environ,
                    {"GIT_INDEX_FILE": "/tmp/fake-index", "GIT_DIR": "/tmp/fake-git", "KEEP_ME": "yes"},
                    clear=False,
                )
            )
            stack.enter_context(patch.object(subprocess, "run", side_effect=fake_run))
            stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
            rc = pre_commit.run_command(("echo", "ok"), self.root, "test")
        self.assertEqual(rc, 0)
        self.assertEqual(len(seen_envs), 1)
        self.assertNotIn("GIT_INDEX_FILE", seen_envs[0])
        self.assertNotIn("GIT_DIR", seen_envs[0])
        self.assertEqual(seen_envs[0].get("KEEP_ME"), "yes")


class PreCommitGitIntegrationTests(unittest.TestCase):
    def test_verify_commit(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            env = {k: v for k, v in os.environ.items() if k not in pre_commit.GIT_HOOK_ENV_VARS}
            env["NEONINK_VERIFY_COMMIT"] = "1"

            def git(*args):
                subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True)

            def hook():
                return subprocess.run([repo / "script/pre-commit"], cwd=repo, env=env, capture_output=True, text=True)

            git("init")
            (repo / "script").mkdir()
            shutil.copy2(SCRIPT, repo / "script/pre-commit")
            verify = repo / "script/verify"
            log = repo / ".git/runs"
            verify.write_text('#!/bin/sh\ntest -z "$NEONINK_VERIFY_COMMIT" || exit 9\necho run >> .git/runs\n')
            verify.chmod(0o755)
            git("add", "script")
            git("-c", "core.hooksPath=script", "-c", "user.name=Test", "-c", "user.email=test@example.com",
                "commit", "--no-gpg-sign", "-m", "verify staged tree")
            self.assertEqual(log.read_text(), "run\n")
            extra = repo / "New.swift"
            extra.write_text("new")
            self.assertNotEqual(hook().returncode, 0)
            git("add", "New.swift")
            extra.write_text("unstaged")
            self.assertNotEqual(hook().returncode, 0)
            self.assertEqual(log.read_text(), "run\n")
            verify.write_text("#!/bin/sh\nexit 7\n")
            git("add", ".")
            for value in ("1", " true ", "YES"):
                env["NEONINK_VERIFY_COMMIT"] = value
                self.assertEqual(hook().returncode, 7)
            verify.write_text("#!/bin/sh\necho changed > New.swift\n")
            git("add", ".")
            self.assertNotEqual(hook().returncode, 0)

            verify.write_text("#!/bin/sh\necho restaged > New.swift\ngit add New.swift\n")
            git("add", ".")
            changed = hook()
            self.assertNotEqual(changed.returncode, 0)
            self.assertIn("the index changed", changed.stderr)

    def test_real_git_hook_flow_with_partial_and_unstaged_edits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            log = repo / ".hook.log"
            (repo / ".githooks").mkdir()
            (repo / "script").mkdir()
            (repo / "Sources" / "NeonInk").mkdir(parents=True)

            shutil.copy2(REPO_ROOT / ".githooks" / "pre-commit", repo / ".githooks" / "pre-commit")
            shutil.copy2(REPO_ROOT / "script" / "pre-commit", repo / "script" / "pre-commit")
            shutil.copy2(REPO_ROOT / "script" / "setup-hooks", repo / "script" / "setup-hooks")
            (repo / ".swiftformat").write_text("--indent 4\n", encoding="utf-8")

            # Stub format.sh: rejects staged stdin containing "BAD_FORMAT"
            fmt = repo / "script" / "format.sh"
            fmt.write_text(
                '#!/bin/sh\n'
                f'printf "fmt:%s\\n" "$*" >> "{log}"\n'
                'if [ "$1" = "--files" ]; then\n'
                '  shift\n'
                '  while [ "$1" != "--lint" ]; do\n'
                '    [ -f "$1" ] || { echo "missing batch input" >&2; exit 2; }\n'
                '    if grep -q BAD_FORMAT "$1"; then echo "bad batch" >&2; exit 1; fi\n'
                '    shift\n'
                '  done\n'
                'fi\n'
                'if [ "$1" = "stdin" ]; then\n'
                '  if grep -q "BAD_FORMAT"; then\n'
                '    echo "mock format error" >&2\n'
                '    exit 1\n'
                '  fi\n'
                '  exit 0\n'
                'fi\n'
                'exit 0\n',
                encoding="utf-8",
            )
            fmt.chmod(0o755)

            # Stub script/test
            tst = repo / "script" / "test"
            tst.write_text(
                f'#!/bin/sh\nprintf "test:%s\\n" "$*" >> "{log}"\nexit 0\n',
                encoding="utf-8",
            )
            tst.chmod(0o755)

            clean_env = pre_commit.clean_child_env()
            clean_env.pop("NEONINK_SKIP_PRE_COMMIT", None)

            def git(*args, check=True):
                return subprocess.run(
                    ["git", *args],
                    cwd=repo,
                    env=clean_env,
                    capture_output=True,
                    text=True,
                    check=check,
                )

            git("init", "-b", "main")
            git("config", "user.email", "test@example.com")
            git("config", "user.name", "Test")
            git("config", "commit.gpgSign", "false")
            (repo / "README.md").write_text("init\n", encoding="utf-8")
            git("add", "README.md")
            git("commit", "-m", "init")

            # Install hooks using script/setup-hooks
            subprocess.run(
                [str(repo / "script" / "setup-hooks")],
                cwd=repo,
                env=clean_env,
                check=True,
                capture_output=True,
            )
            self.assertEqual(git("config", "core.hooksPath").stdout.strip(), ".githooks")

            # 1. Docs-only commit skips format and test
            (repo / "README.md").write_text("updated\n", encoding="utf-8")
            git("add", "README.md")
            git("commit", "-m", "docs")
            self.assertFalse(log.exists())

            # 2. Staged bad Swift fails even if working tree was fixed without re-staging
            a_swift = repo / "Sources" / "NeonInk" / "A.swift"
            a_swift.write_text("let BAD_FORMAT = 1\n", encoding="utf-8")
            git("add", "Sources/NeonInk/A.swift")
            a_swift.write_text("let good = 1\n", encoding="utf-8")
            r_bad = git("commit", "-m", "bad staged", check=False)
            self.assertNotEqual(r_bad.returncode, 0)
            self.assertIn("mock format error", r_bad.stderr)
            self.assertNotIn("test:", log.read_text(encoding="utf-8"))

            # 3. Re-stage formatted A.swift while keeping an UNSTAGED bad B.swift -> passes format & runs test
            log.unlink()
            b_swift = repo / "Sources" / "NeonInk" / "B.swift"
            b_swift.write_text("let BAD_FORMAT = 2\n", encoding="utf-8")
            git("add", "Sources/NeonInk/A.swift")
            git("commit", "-m", "good staged")
            lines = log.read_text(encoding="utf-8").splitlines()
            self.assertTrue(any(l.startswith("fmt:stdin") for l in lines), lines)
            self.assertIn("test:", lines)

            # Batch lint must still reject bad staged bytes even after a local fix.
            extra = repo / "Sources/NeonInk/With space.swift"
            extra.write_text("let x = 1\n")
            git("add", str(extra), str(b_swift))
            b_swift.write_text("let fixed = 2\n")
            failed = git("commit", "-m", "bad batch", check=False)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("bad batch", failed.stderr)
            self.assertIn("formatting check failed", failed.stderr)
            # The path with a space is now the only bad staged file.
            extra.write_text("let BAD_FORMAT = 3\n")
            git("add", str(b_swift), str(extra))
            extra.write_text("let x = 1\n")
            failed = git("commit", "-m", "bad path with a space", check=False)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("bad batch", failed.stderr)
            git("add", str(extra))
            extra.write_text("let BAD_FORMAT = 3\n")
            git("commit", "-m", "good batch")
            self.assertEqual(log.read_text().count("fmt:--files"), 3)

            cr = repo / "Sources/NeonInk/A\rB.swift"
            lf = repo / "Sources/NeonInk/A\nB.swift"
            cr.write_text("let BAD_FORMAT = 4\n")
            lf.write_text("let x = 1\n")
            git("add", str(cr), str(lf))
            failed = git("commit", "-m", "distinct paths", check=False)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("mock format error", failed.stderr)
            git("reset", "--", str(cr), str(lf))

            comma = repo / "Sources/NeonInk/One,two.swift"
            comma.write_text("let x = 1\n")
            git("add", str(comma), str(extra))
            log.unlink()
            failed = git("commit", "-m", "comma fallback", check=False)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("mock format error", failed.stderr)
            self.assertEqual(log.read_text().count("fmt:stdin"), 2)


if __name__ == "__main__":
    unittest.main()
