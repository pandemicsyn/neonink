"""Keep the SwiftPM graph and direct imports of the portable targets small."""

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Check both product and package identity, including conditional dependencies.
DEPENDENCIES = {
    "NeonInkDocuments": set(),
    "NeonInkCore": {
        ("NeonInkDocuments", None),
        ("MarkdownKit", "MarkdownKit"),
        ("Markdown", "swift-markdown"),
        ("Yams", "Yams"),
    },
    "NeonInkKit": {("NeonInkCore", None)},
}
SYSTEM_MODULES = set("""
    CoreFoundation CoreGraphics CoreServices CryptoKit Darwin Dispatch Foundation
    ImageIO Observation SQLite3 Swift UniformTypeIdentifiers os simd
""".split())


def dependency_id(dependency):
    if "product" in dependency:
        return tuple(dependency["product"][:2])
    for kind in ("byName", "target"):
        if kind in dependency:
            return dependency[kind][0], None
    raise ValueError(f"Unknown SwiftPM dependency {dependency}")


def imported_modules(paths):
    swift = Path(subprocess.check_output(["xcrun", "--find", "swift"], text=True).strip())
    host = swift.parent.parent / "lib/swift/host"
    return json.loads(subprocess.check_output([
        swift, "-I", host, "-L", host, ROOT / "script/Imports.swift", *paths,
    ]))


class PortabilityTests(unittest.TestCase):
    def test_package_boundaries(self):
        package = json.loads(subprocess.check_output(["swift", "package", "dump-package"], cwd=ROOT))
        targets = {target["name"]: target for target in package["targets"]}
        platforms = {item["platformName"]: item["version"] for item in package["platforms"]}
        self.assertEqual(platforms["ios"], "18.4")
        permissions = {}
        for name, expected in DEPENDENCIES.items():
            with self.subTest(target=name):
                target = targets[name]
                actual = {dependency_id(dep) for dep in target["dependencies"]}
                self.assertEqual(actual, expected)
                directory = ROOT / (target.get("path") or f"Sources/{name}")
                sources = list(directory.rglob("*.swift"))
                self.assertTrue(sources, directory)
                allowed = SYSTEM_MODULES | {module for module, _ in expected}
                # Apple ships zlib in both SDKs. Only Core reads Bear ZIP archives.
                if name == "NeonInkCore":
                    allowed.add("zlib")
                # Collect uses the HTML parser and IP address types in both Apple SDKs.
                if name == "NeonInkKit":
                    allowed.update({"libxml2", "Network"})
                permissions.update({str(path): allowed for path in sources})
        imports = imported_modules(permissions)
        for path, allowed in permissions.items():
            unexpected = set(imports[path]) - allowed
            self.assertFalse(unexpected, f"{path}: unexpected imports {unexpected}")

    def test_import_forms(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "Example.swift"
            path.write_text('''
                // import UIKit
                let sample = "import Cocoa"
                #if os(macOS)
                    @_exported import AppKit
                #else
                    public import struct SwiftUI.Text
                #endif
                import /* comment */ MCP; import NIOCore
            ''')
            self.assertEqual(
                set(imported_modules([path])[str(path)]),
                {"AppKit", "SwiftUI", "MCP", "NIOCore"},
            )

    def test_dependency_forms(self):
        self.assertEqual(dependency_id({"target": ["NeonInk", None]}), ("NeonInk", None))
        self.assertEqual(dependency_id({"byName": ["NeonInkRendering", None]}), ("NeonInkRendering", None))
        self.assertEqual(
            dependency_id({"product": ["NIOCore", "swift-nio", None, {"platformNames": ["macos"]}]}),
            ("NIOCore", "swift-nio"),
        )
