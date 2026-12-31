import AppKit
import NeonInkCore

/// TextKit may request paragraphs in any order. Keep tokenization local to the
/// requested line so a keystroke never has to recolor the rest of a fence.
@MainActor
struct LiveCodeSyntax {
    private let colors: [NSColor]

    init(theme: ResolvedThemeSnapshot) {
        let palette = MarkdownDocumentRenderer.syntaxColors(for: theme.colors, useExtendedPalette: theme.useExtendedPalette)
        colors = [palette.comment, palette.string, palette.number, palette.keyword]
    }

    func apply(to display: NSMutableAttributedString, language: String) {
        guard display.length <= 4096, language.utf8.count <= 32, let grammar = Grammar(language) else { return }
        let range = NSRange(location: 0, length: display.length)
        let source = display.string
        grammar.pattern.enumerateMatches(in: source, range: range) { match, _, _ in
            guard let match else { return }
            for index in colors.indices where match.range(at: index + 1).location != NSNotFound {
                display.addAttribute(.foregroundColor, value: colors[index], range: match.range)
                break
            }
        }
    }

    private enum Grammar {
        case javascript, swift, python, ruby, shell, sql, json, config, cFamily, go, rust, lua, html, css

        init?(_ language: String) {
            switch language {
            case "javascript", "js", "jsx", "typescript", "ts", "tsx": self = .javascript
            case "swift", "swift5", "swift6", "swiftlang": self = .swift
            case "python", "py": self = .python
            case "ruby", "rb": self = .ruby
            case "bash", "sh", "shell", "zsh": self = .shell
            case "sql": self = .sql
            case "json": self = .json
            case "yaml", "yml", "toml", "r", "perl": self = .config
            case "c", "cpp", "c++", "objc", "objective-c", "cs", "csharp", "c#", "java", "kotlin", "kt", "scala", "php": self = .cFamily
            case "go", "golang": self = .go
            case "rust", "rs": self = .rust
            case "lua": self = .lua
            case "html": self = .html
            case "css": self = .css
            default: return nil
            }
        }

        private var comment: String {
            switch self {
            case .python, .ruby, .shell, .config: "#.*"
            case .sql, .lua: "--.*"
            case .html: "<!--.*?(?:-->|$)"
            case .css: #"/\*.*?(?:\*/|$)"#
            case .json: "(?!)"
            default: #"//.*|/\*.*?(?:\*/|$)"#
            }
        }

        private var keywords: String {
            switch self {
            case .javascript: "as async await break case catch class const continue default delete do else enum export extends false finally for from function if implements import in instanceof interface let new null of private public readonly return static switch this throw true try type typeof undefined var void while yield"
            case .swift: "actor as async await break case catch class continue default defer do else enum extension false for func guard if import in init is let mutating nil private protocol public return self static struct switch throw throws true try var where while"
            case .python: "and as assert async await break class continue def elif else except False finally for from if import in is lambda None not or pass raise return True try while with yield"
            case .ruby: "begin break case class def do else elsif end false if module next nil require rescue return self then true unless when while yield"
            case .shell: "case do done echo elif else esac exit export fi for function if in local return set source then until while"
            case .sql: "alter and as asc by case create delete desc distinct drop else end false from group having in index insert into is join left limit not null on or order primary right select set table then true union update values when where with"
            case .json, .config: "true false null"
            case .cFamily: "abstract auto bool boolean break case catch char class const continue default do double else enum extends false final float for fun if import int interface long namespace new null private protected public return static struct switch this throw true try using val var void while"
            case .go: "break case chan const continue default defer else false for func go if import interface map nil package range return select struct switch true type var"
            case .rust: "as async await break const continue else enum false fn for if impl in let loop match mod move mut pub ref return self struct trait true type use where while"
            case .lua: "and break do else elseif end false for function if in local nil not or repeat return then true until while"
            case .html: "html head body div span a img p script style title link class id href src"
            case .css: "color background display margin padding border width height font position"
            }
        }

        @MainActor private static var patterns: [Grammar: NSRegularExpression] = [:]

        @MainActor var pattern: NSRegularExpression {
            if let cached = Self.patterns[self] { return cached }
            // A single pass keeps comment markers inside strings literal and vice versa.
            // An unfinished string consumes the rest of this line. Otherwise
            // every escaped quote can start another scan to the end.
            let strings = #""(?:[^"\\]|\\.)*(?:"|\\?$)|'(?:[^'\\]|\\.)*(?:'|\\?$)|`(?:[^`\\]|\\.)*(?:`|\\?$)"#
            let numbers = #"\b(?:0[xX][\da-fA-F]+|0[bB][01]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#
            let words = keywords.replacingOccurrences(of: " ", with: "|")
            let pattern = #"(\#(comment))|(\#(strings))|(\#(numbers))|\b(\#(words))\b"#
            let result = try! NSRegularExpression(pattern: pattern, options: self == .sql ? .caseInsensitive : [])
            Self.patterns[self] = result
            return result
        }
    }
}
