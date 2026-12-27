"""Keep the SwiftPM graph and direct imports of the portable targets small."""

import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

if __package__:
    from .swift_package import package_manifest
else:
    from swift_package import package_manifest

ROOT = Path(__file__).resolve().parents[1]
# Check both product and package identity, including conditional dependencies.
DEPENDENCIES = {
    "NeonInkDocuments": set(),
    "NeonInkCore": {
        ("NeonInkDocuments", None),
        ("MarkdownKit", "MarkdownKit"),
        ("Markdown", "swift-markdown"),
        ("cmark-gfm", "swift-cmark"),
        ("cmark-gfm-extensions", "swift-cmark"),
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
    def test_manifest_reads_share_a_result_without_using_the_build_directory(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(subprocess, "check_output") as dump:
            dump.return_value = b'{"targets": []}'
            for _ in range(2):
                self.assertEqual(package_manifest(directory), {"targets": []})
            dump.assert_called_once()
            command = dump.call_args.args[0]
            self.assertEqual(command[:3], ["swift", "package", "--scratch-path"])
            self.assertFalse(Path(command[3]).exists())
            self.assertEqual(command[-1], "dump-package")
            self.assertEqual(dump.call_args.kwargs["cwd"], directory)

    def test_package_boundaries(self):
        package = package_manifest(ROOT)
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
                    # cmark's Clang module names differ from the SwiftPM products.
                    allowed.update({"cmark_gfm", "cmark_gfm_extensions"})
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

    def test_package_boundary_detects_conditional_and_local_dependencies(self):
        with tempfile.TemporaryDirectory() as directory:
            Path(directory, "Package.swift").write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "Fixture",
    dependencies: [.package(path: "../swift-nio")],
    targets: [
        .target(name: "NeonInkDocuments"),
        .target(name: "NeonInkRendering"),
        .target(name: "NeonInkCore", dependencies: [
            "NeonInkDocuments",
            .target(name: "NeonInkRendering"),
            .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: [.macOS]))
        ])
    ]
)
''')
            package = package_manifest(directory)
        core = next(target for target in package["targets"] if target["name"] == "NeonInkCore")
        actual = {dependency_id(dep) for dep in core["dependencies"]}
        self.assertIn(("NeonInkDocuments", None), actual)
        self.assertEqual(
            actual - DEPENDENCIES["NeonInkCore"],
            {("NeonInkRendering", None), ("NIOCore", "swift-nio")},
        )
