"""Bundle the debug app and its matching helper for demo/launch --agents."""

from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

import release_macos
from swift_work import checkout_lock


def stage_demo(session: Path) -> Path:
    root = release_macos.ROOT
    session = session.resolve(strict=True)
    if session.parent != (root / ".build").resolve() or not re.fullmatch(r"aurora\.[A-Za-z0-9]+", session.name):
        raise ValueError("Expected a demo session under .build.")
    destination = session / "Neon Ink Dev.app"
    if destination.exists() or destination.is_symlink():
        raise FileExistsError(destination)
    with tempfile.TemporaryDirectory(dir=session) as folder, checkout_lock(root):
        stage = Path(folder)
        commit = release_macos.read("git", "rev-parse", "--short", "HEAD")
        release_macos.stage_app(stage, "1.0.0", commit, "-", root / ".build/debug")
        app = stage / "Neon Ink.app"
        contents = app / "Contents"
        signing = subprocess.check_output(
            ["codesign", "-dv", "--verbose=4", contents / "Helpers/neonink"], text=True, stderr=subprocess.STDOUT
        )
        match = re.search(r"^CDHash=([0-9a-f]{40})$", signing, re.MULTILINE)
        if not match:
            raise RuntimeError("Could not identify the bundled demo helper.")
        plist = contents / "Info.plist"
        info = plistlib.loads(plist.read_bytes())
        # A demo should never claim note links or become the default Markdown editor.
        for key in ("CFBundleURLTypes", "CFBundleDocumentTypes", "UTImportedTypeDeclarations", "UTExportedTypeDeclarations",
                    *release_macos.SENTRY_KEYS):
            info.pop(key, None)
        info.update(CFBundleIdentifier="app.neonink.dev." + session.name, CFBundleName="Neon Ink Dev",
                    CFBundleDisplayName="Neon Ink Dev", NeonInkHelperCDHash=match[1])
        plist.write_bytes(plistlib.dumps(info))
        release_macos.run("codesign", "--force", "--sign", "-", "--identifier", info["CFBundleIdentifier"], app)
        release_macos.run("codesign", "--verify", "--strict", "--deep", app)
        return app.rename(destination)


if __name__ == "__main__":
    print(stage_demo(Path(sys.argv[1])))
