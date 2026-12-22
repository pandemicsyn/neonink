import Foundation
import SwiftParser
import SwiftSyntax

/// Parse without evaluating #if so platform-specific imports cannot hide on the host.
final class Imports: SyntaxVisitor {
    var modules: Set<String> = []

    override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
        if let module = node.path.first {
            modules.insert(module.name.text.trimmingCharacters(in: CharacterSet(charactersIn: "`")))
        }
        return .skipChildren
    }
}

var imports: [String: Set<String>] = [:]
for path in CommandLine.arguments.dropFirst() {
    let visitor = Imports(viewMode: .sourceAccurate)
    visitor.walk(Parser.parse(source: try String(contentsOfFile: path, encoding: .utf8)))
    imports[path] = visitor.modules
}

FileHandle.standardOutput.write(try JSONEncoder().encode(imports))
