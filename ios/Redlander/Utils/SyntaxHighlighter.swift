import CryptoKit
import SwiftUI
import UIKit

/// Fast, zero-dependency lexical syntax highlighter for iOS SwiftUI code blocks and
/// remote source file previews. Supports Swift, Rust, Lua, Python, JS/TS, Shell/PowerShell,
/// JSON/YAML/TOML, Go, C/C++/C#/Java/Kotlin, SQL, HTML/XML, CSS, and Diff.
enum SyntaxHighlighter {
    enum Language: String {
        case swift, rust, lua, python, javascript, typescript, shell, powershell
        case json, yaml, toml, go, cLike, sql, markup, css, diff, plain

        var displayLabel: String {
            switch self {
            case .swift: return "SWIFT"
            case .rust: return "RUST"
            case .lua: return "LUA"
            case .python: return "PYTHON"
            case .javascript: return "JS"
            case .typescript: return "TS"
            case .shell: return "SHELL"
            case .powershell: return "POWERSHELL"
            case .json: return "JSON"
            case .yaml: return "YAML"
            case .toml: return "TOML"
            case .go: return "GO"
            case .cLike: return "C/C++"
            case .sql: return "SQL"
            case .markup: return "HTML/XML"
            case .css: return "CSS"
            case .diff: return "DIFF"
            case .plain: return "CODE"
            }
        }

        var badgeColor: Color {
            switch self {
            case .swift: return .orange
            case .rust: return Color(red: 0.85, green: 0.36, blue: 0.18)
            case .lua: return .blue
            case .python: return Color(red: 0.22, green: 0.56, blue: 0.85)
            case .javascript: return .yellow
            case .typescript: return Color(red: 0.19, green: 0.47, blue: 0.78)
            case .shell, .powershell: return .green
            case .json, .yaml, .toml: return .purple
            case .go: return .cyan
            case .sql: return .pink
            case .diff: return .teal
            default: return .secondary
            }
        }

        static func resolve(hint: String?, filename: String? = nil) -> Language {
            let raw = (hint ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !raw.isEmpty {
                if let matched = matchToken(raw) { return matched }
            }
            if let filename {
                let ext = (filename as NSString).pathExtension.lowercased()
                if let matched = matchToken(ext) { return matched }
                let lower = filename.lowercased()
                if lower == "dockerfile" || lower == "makefile" { return .shell }
            }
            return .plain
        }

        private static func matchToken(_ token: String) -> Language? {
            switch token {
            case "swift": return .swift
            case "rs", "rust": return .rust
            case "lua": return .lua
            case "py", "python", "python3": return .python
            case "js", "jsx", "javascript", "mjs", "cjs": return .javascript
            case "ts", "tsx", "typescript": return .typescript
            case "sh", "bash", "zsh", "shell", "console", "fish": return .shell
            case "ps1", "psm1", "pwsh", "powershell": return .powershell
            case "json", "jsonc", "jsonl": return .json
            case "yml", "yaml": return .yaml
            case "toml": return .toml
            case "go", "golang": return .go
            case "c", "h", "cc", "cpp", "cxx", "hpp", "cs", "csharp", "java", "kt", "kotlin", "m", "mm":
                return .cLike
            case "sql", "sqlite", "postgres", "mysql": return .sql
            case "html", "htm", "xml", "plist", "svg", "xcconfig": return .markup
            case "css", "scss", "less": return .css
            case "diff", "patch": return .diff
            default: return nil
            }
        }
    }

    // MARK: - Adaptive Light / Dark Token Palette (Xcode / GitHub inspired)

    private struct Palette {
        static let keyword = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.99, green: 0.42, blue: 0.64, alpha: 1)   // pink-magenta
                : UIColor(red: 0.67, green: 0.05, blue: 0.57, alpha: 1)
        })
        static let string = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.99, green: 0.52, blue: 0.42, alpha: 1)   // warm coral
                : UIColor(red: 0.77, green: 0.10, blue: 0.09, alpha: 1)
        })
        static let comment = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.49, green: 0.56, blue: 0.62, alpha: 1)   // slate gray
                : UIColor(red: 0.36, green: 0.43, blue: 0.48, alpha: 1)
        })
        static let number = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.85, green: 0.78, blue: 0.47, alpha: 1)   // warm gold
                : UIColor(red: 0.11, green: 0.00, blue: 0.81, alpha: 1)
        })
        static let typeName = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.49, green: 0.85, blue: 0.96, alpha: 1)   // sky cyan
                : UIColor(red: 0.11, green: 0.43, blue: 0.50, alpha: 1)
        })
        static let function = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.42, green: 0.73, blue: 0.99, alpha: 1)   // crisp blue
                : UIColor(red: 0.20, green: 0.38, blue: 0.73, alpha: 1)
        })
        static let attribute = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.98, green: 0.68, blue: 0.36, alpha: 1)   // amber
                : UIColor(red: 0.58, green: 0.32, blue: 0.04, alpha: 1)
        })
        static let propertyKey = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.52, green: 0.87, blue: 0.64, alpha: 1)   // mint green
                : UIColor(red: 0.06, green: 0.45, blue: 0.26, alpha: 1)
        })
        static let variable = Color(UIColor { t in
            t.userInterfaceStyle == .dark
                ? UIColor(red: 0.62, green: 0.85, blue: 0.99, alpha: 1)
                : UIColor(red: 0.04, green: 0.35, blue: 0.62, alpha: 1)
        })
        static let diffAdd = Color.green
        static let diffDel = Color.red
        static let diffHunk = Color.blue
    }

    // MARK: - Thread-Safe LRU Caches

    private final class CachedAttributed {
        let value: AttributedString
        init(_ value: AttributedString) { self.value = value }
    }

    private final class CachedLines {
        let lines: [AttributedString]
        init(_ lines: [AttributedString]) { self.lines = lines }
    }

    private static let blockCache: NSCache<NSString, CachedAttributed> = {
        let c = NSCache<NSString, CachedAttributed>()
        c.countLimit = 256
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    private static let linesCache: NSCache<NSString, CachedLines> = {
        let c = NSCache<NSString, CachedLines>()
        c.countLimit = 48
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()

    private static func cacheKey(prefix: String, text: String) -> NSString {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(prefix):\(text.utf8.count):\(hex)" as NSString
    }

    // MARK: - Public API

    /// Highlights a full code block into a single `AttributedString` (LRU cached).
    static func highlight(_ code: String, language hint: String?, filename: String? = nil) -> AttributedString {
        let lang = Language.resolve(hint: hint, filename: filename)
        if lang == .plain || code.count > 120_000 {
            return AttributedString(code)
        }
        let key = cacheKey(prefix: lang.rawValue, text: code)
        if let hit = blockCache.object(forKey: key) {
            return hit.value
        }
        let lines = code.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let highlighted = highlightLines(lines, language: lang)
        var combined = AttributedString()
        for (idx, lineAttr) in highlighted.enumerated() {
            if idx > 0 {
                combined.append(AttributedString("\n"))
            }
            combined.append(lineAttr)
        }
        blockCache.setObject(CachedAttributed(combined), forKey: key, cost: max(1, code.utf8.count * 4))
        return combined
    }

    /// Highlights an array of lines while tracking multi-line comments across lines (LRU cached).
    static func highlightLines(_ lines: [String], language: Language) -> [AttributedString] {
        if language == .plain {
            return lines.map { AttributedString($0.isEmpty ? " " : $0) }
        }
        let joined = lines.joined(separator: "\n")
        let key = cacheKey(prefix: "lines:\(language.rawValue)", text: joined)
        if let hit = linesCache.object(forKey: key) {
            return hit.lines
        }
        let out: [AttributedString]
        if language == .diff {
            out = lines.map(highlightDiffLine)
        } else {
            var inBlockComment = false
            var built: [AttributedString] = []
            built.reserveCapacity(lines.count)
            for line in lines {
                if line.isEmpty {
                    built.append(AttributedString(" "))
                    continue
                }
                switch language {
                case .json:
                    built.append(highlightJSONLine(line))
                case .yaml, .toml:
                    built.append(highlightConfigLine(line, isTOML: language == .toml))
                case .markup:
                    built.append(highlightMarkupLine(line))
                default:
                    built.append(highlightCodeLine(line, language: language, inBlockComment: &inBlockComment))
                }
            }
            out = built
        }
        linesCache.setObject(CachedLines(out), forKey: key, cost: max(1, joined.utf8.count * 4))
        return out
    }

    // MARK: - Diff Highlighter

    private static func highlightDiffLine(_ line: String) -> AttributedString {
        var attr = AttributedString(line)
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            attr.foregroundColor = Palette.diffAdd
            attr.backgroundColor = Color.green.opacity(0.12)
        } else if line.hasPrefix("-") && !line.hasPrefix("---") {
            attr.foregroundColor = Palette.diffDel
            attr.backgroundColor = Color.red.opacity(0.12)
        } else if line.hasPrefix("@@") {
            attr.foregroundColor = Palette.diffHunk
            attr.backgroundColor = Color.blue.opacity(0.10)
        } else if line.hasPrefix("diff ") || line.hasPrefix("index ") || line.hasPrefix("+++") || line.hasPrefix("---") {
            attr.foregroundColor = Palette.comment
        }
        return attr
    }

    // MARK: - JSON Highlighter

    private static func highlightJSONLine(_ line: String) -> AttributedString {
        var out = AttributedString()
        let chars = Array(line)
        let n = chars.count
        var i = 0
        while i < n {
            let ch = chars[i]
            if ch == "\"" {
                let start = i
                i += 1
                var escaped = false
                while i < n {
                    if escaped {
                        escaped = false
                    } else if chars[i] == "\\" {
                        escaped = true
                    } else if chars[i] == "\"" {
                        i += 1
                        break
                    }
                    i += 1
                }
                // Look ahead for ':' to distinguish object key vs string value
                var j = i
                while j < n && (chars[j] == " " || chars[j] == "\t") { j += 1 }
                let isKey = (j < n && chars[j] == ":")
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = isKey ? Palette.propertyKey : Palette.string
                out.append(seg)
            } else if ch == "-" || ch.isNumber {
                let start = i
                i += 1
                while i < n && (chars[i].isNumber || chars[i] == "." || chars[i] == "e" || chars[i] == "E" || chars[i] == "+" || chars[i] == "-") {
                    i += 1
                }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.number
                out.append(seg)
            } else if ch.isLetter {
                let start = i
                while i < n && chars[i].isLetter { i += 1 }
                let word = String(chars[start..<i])
                var seg = AttributedString(word)
                if word == "true" || word == "false" || word == "null" {
                    seg.foregroundColor = Palette.keyword
                }
                out.append(seg)
            } else {
                out.append(AttributedString(String(ch)))
                i += 1
            }
        }
        return out
    }

    // MARK: - YAML / TOML Highlighter

    private static func highlightConfigLine(_ line: String, isTOML: Bool) -> AttributedString {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("#") {
            var seg = AttributedString(line)
            seg.foregroundColor = Palette.comment
            return seg
        }
        if isTOML && trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            var seg = AttributedString(line)
            seg.foregroundColor = Palette.typeName
            return seg
        }
        // Highlight key before ':' (YAML) or '=' (TOML)
        let sep: Character = isTOML ? "=" : ":"
        if let idx = line.firstIndex(of: sep) {
            let keyPart = String(line[..<idx])
            let keyTrim = keyPart.trimmingCharacters(in: .whitespaces)
            if !keyTrim.isEmpty && !keyTrim.hasPrefix("\"") && !keyTrim.hasPrefix("'") && !keyTrim.hasPrefix("http") {
                var out = AttributedString()
                var k = AttributedString(keyPart)
                k.foregroundColor = Palette.propertyKey
                out.append(k)
                out.append(AttributedString(String(sep)))
                let rest = String(line[line.index(after: idx)...])
                var dummy = false
                out.append(highlightCodeLine(rest, language: isTOML ? .toml : .yaml, inBlockComment: &dummy))
                return out
            }
        }
        var dummy = false
        return highlightCodeLine(line, language: isTOML ? .toml : .yaml, inBlockComment: &dummy)
    }

    // MARK: - HTML / XML / Plist Highlighter

    private static func highlightMarkupLine(_ line: String) -> AttributedString {
        var out = AttributedString()
        let chars = Array(line)
        let n = chars.count
        var i = 0
        while i < n {
            if i + 3 < n && chars[i] == "<" && chars[i + 1] == "!" && chars[i + 2] == "-" && chars[i + 3] == "-" {
                var seg = AttributedString(String(chars[i..<n]))
                seg.foregroundColor = Palette.comment
                out.append(seg)
                break
            } else if chars[i] == "<" {
                let start = i
                i += 1
                if i < n && (chars[i] == "/" || chars[i] == "?" || chars[i] == "!") { i += 1 }
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "-" || chars[i] == ":" || chars[i] == "_") {
                    i += 1
                }
                var tag = AttributedString(String(chars[start..<i]))
                tag.foregroundColor = Palette.keyword
                out.append(tag)
            } else if chars[i] == "\"" || chars[i] == "'" {
                let quote = chars[i]
                let start = i
                i += 1
                while i < n && chars[i] != quote { i += 1 }
                if i < n { i += 1 }
                var str = AttributedString(String(chars[start..<i]))
                str.foregroundColor = Palette.string
                out.append(str)
            } else {
                out.append(AttributedString(String(chars[i])))
                i += 1
            }
        }
        return out
    }

    // MARK: - General Lexical Code Highlighter

    private static func highlightCodeLine(
        _ line: String,
        language: Language,
        inBlockComment: inout Bool
    ) -> AttributedString {
        let chars = Array(line)
        let n = chars.count
        var i = 0
        var out = AttributedString()
        let kwSet = keywords(for: language)

        let supportsSlashComment: Bool = {
            switch language {
            case .swift, .rust, .javascript, .typescript, .go, .cLike, .css: return true
            default: return false
            }
        }()
        let supportsHashComment: Bool = {
            switch language {
            case .python, .shell, .powershell, .yaml, .toml: return true
            default: return false
            }
        }()
        let supportsDashComment = (language == .lua || language == .sql)

        while i < n {
            // Continue active multi-line block comment
            if inBlockComment {
                let start = i
                if language == .lua {
                    while i + 1 < n && !(chars[i] == "]" && chars[i + 1] == "]") { i += 1 }
                    if i + 1 < n {
                        i += 2
                        inBlockComment = false
                    } else {
                        i = n
                    }
                } else {
                    while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                    if i + 1 < n {
                        i += 2
                        inBlockComment = false
                    } else {
                        i = n
                    }
                }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.comment
                out.append(seg)
                continue
            }

            let ch = chars[i]

            // 1. Line & Block Comments
            if supportsSlashComment && i + 1 < n && ch == "/" && chars[i + 1] == "/" {
                var seg = AttributedString(String(chars[i..<n]))
                seg.foregroundColor = Palette.comment
                out.append(seg)
                break
            }
            if supportsSlashComment && i + 1 < n && ch == "/" && chars[i + 1] == "*" {
                let start = i
                i += 2
                inBlockComment = true
                while i + 1 < n {
                    if chars[i] == "*" && chars[i + 1] == "/" {
                        i += 2
                        inBlockComment = false
                        break
                    }
                    i += 1
                }
                if inBlockComment { i = n }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.comment
                out.append(seg)
                continue
            }
            if supportsDashComment && i + 1 < n && ch == "-" && chars[i + 1] == "-" {
                if language == .lua && i + 3 < n && chars[i + 2] == "[" && chars[i + 3] == "[" {
                    let start = i
                    i += 4
                    inBlockComment = true
                    while i + 1 < n {
                        if chars[i] == "]" && chars[i + 1] == "]" {
                            i += 2
                            inBlockComment = false
                            break
                        }
                        i += 1
                    }
                    if inBlockComment { i = n }
                    var seg = AttributedString(String(chars[start..<i]))
                    seg.foregroundColor = Palette.comment
                    out.append(seg)
                    continue
                }
                var seg = AttributedString(String(chars[i..<n]))
                seg.foregroundColor = Palette.comment
                out.append(seg)
                break
            }
            if supportsHashComment && ch == "#" {
                var seg = AttributedString(String(chars[i..<n]))
                seg.foregroundColor = Palette.comment
                out.append(seg)
                break
            }

            // 2. Strings ("...", '...', `...`)
            if ch == "\"" || ch == "`" || (ch == "'" && language != .rust) {
                let quote = ch
                let start = i
                i += 1
                var escaped = false
                while i < n {
                    if escaped {
                        escaped = false
                    } else if chars[i] == "\\" && quote != "`" {
                        escaped = true
                    } else if chars[i] == quote {
                        i += 1
                        break
                    }
                    i += 1
                }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.string
                out.append(seg)
                continue
            }

            // 3. Attributes / Decorators (@State, #[derive(...)])
            if ch == "@" && (language == .swift || language == .python || language == .typescript || language == .cLike) {
                let start = i
                i += 1
                while i < n && isIdentPart(chars[i]) { i += 1 }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.attribute
                out.append(seg)
                continue
            }
            if language == .rust && ch == "#" && i + 1 < n && (chars[i + 1] == "[" || (chars[i + 1] == "!" && i + 2 < n && chars[i + 2] == "[")) {
                let start = i
                var depth = 0
                while i < n {
                    if chars[i] == "[" { depth += 1 }
                    else if chars[i] == "]" {
                        depth -= 1
                        i += 1
                        if depth <= 0 { break }
                        continue
                    }
                    i += 1
                }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.attribute
                out.append(seg)
                continue
            }

            // 4. Shell / PowerShell variables ($VAR, ${VAR}, $env:PATH)
            if ch == "$" && (language == .shell || language == .powershell) {
                let start = i
                i += 1
                if i < n && chars[i] == "{" {
                    while i < n && chars[i] != "}" { i += 1 }
                    if i < n { i += 1 }
                } else {
                    while i < n && (isIdentPart(chars[i]) || chars[i] == ":") { i += 1 }
                }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.variable
                out.append(seg)
                continue
            }

            // 5. Numbers (decimal, hex 0x..., floats)
            if ch.isNumber && (i == 0 || !isIdentPart(chars[i - 1])) {
                let start = i
                if ch == "0" && i + 1 < n && (chars[i + 1] == "x" || chars[i + 1] == "X" || chars[i + 1] == "b" || chars[i + 1] == "o") {
                    i += 2
                    while i < n && (chars[i].isHexDigit || chars[i] == "_") { i += 1 }
                } else {
                    while i < n && (chars[i].isNumber || chars[i] == "_" || (chars[i] == "." && i + 1 < n && chars[i + 1].isNumber)) {
                        i += 1
                    }
                }
                var seg = AttributedString(String(chars[start..<i]))
                seg.foregroundColor = Palette.number
                out.append(seg)
                continue
            }

            // 6. Identifiers, Keywords, Types, Functions, Rust Macros
            if isIdentStart(ch) {
                let start = i
                while i < n && isIdentPart(chars[i]) { i += 1 }
                let isRustMacro = (language == .rust && i < n && chars[i] == "!")
                if isRustMacro { i += 1 }
                let word = String(chars[start..<i])
                let lookup = (language == .sql || language == .powershell) ? word.lowercased() : word
                var seg = AttributedString(word)
                if isRustMacro {
                    seg.foregroundColor = Palette.attribute
                } else if kwSet.contains(lookup) {
                    seg.foregroundColor = Palette.keyword
                } else if let first = word.first, first.isUppercase, word.count > 1, word.contains(where: \.isLowercase) {
                    seg.foregroundColor = Palette.typeName
                } else if i < n && chars[i] == "(" {
                    seg.foregroundColor = Palette.function
                } else if language == .rust && rustPrimitiveTypes.contains(word) {
                    seg.foregroundColor = Palette.typeName
                }
                out.append(seg)
                continue
            }

            // 7. Plain punctuation / whitespace
            let start = i
            i += 1
            while i < n && !isInterestingChar(chars[i]) { i += 1 }
            out.append(AttributedString(String(chars[start..<i])))
        }
        return out
    }

    private static func isIdentStart(_ c: Character) -> Bool {
        c == "_" || c.isLetter
    }

    private static func isIdentPart(_ c: Character) -> Bool {
        c == "_" || c.isLetter || c.isNumber
    }

    private static func isInterestingChar(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_" || c == "\"" || c == "'" || c == "`"
            || c == "/" || c == "#" || c == "-" || c == "@" || c == "$"
    }

    private static let rustPrimitiveTypes: Set<String> = [
        "bool", "char", "str", "u8", "u16", "u32", "u64", "u128", "usize",
        "i8", "i16", "i32", "i64", "i128", "isize", "f32", "f64",
    ]

    private static func keywords(for lang: Language) -> Set<String> {
        switch lang {
        case .swift:
            return [
                "import", "struct", "class", "actor", "enum", "protocol", "extension", "typealias",
                "func", "init", "deinit", "let", "var", "private", "fileprivate", "internal", "public",
                "open", "static", "final", "override", "mutating", "nonisolated", "async", "await",
                "throws", "rethrows", "try", "catch", "throw", "if", "else", "guard", "switch",
                "case", "default", "for", "in", "while", "repeat", "break", "continue", "return",
                "defer", "where", "some", "any", "self", "Self", "super", "nil", "true", "false",
                "as", "is", "weak", "unowned", "inout", "get", "set",
            ]
        case .rust:
            return [
                "fn", "let", "mut", "const", "static", "pub", "crate", "super", "self", "Self",
                "struct", "enum", "union", "trait", "impl", "type", "mod", "use", "as", "where",
                "async", "await", "move", "ref", "in", "for", "loop", "while", "if", "else",
                "match", "return", "break", "continue", "unsafe", "extern", "dyn", "true", "false",
            ]
        case .lua:
            return [
                "local", "function", "end", "if", "then", "elseif", "else", "for", "in", "do",
                "while", "repeat", "until", "return", "break", "goto", "and", "or", "not",
                "nil", "true", "false", "self", "require", "pairs", "ipairs", "pcall", "xpcall",
                "tostring", "tonumber", "type", "table", "math", "string",
            ]
        case .python:
            return [
                "def", "class", "import", "from", "as", "if", "elif", "else", "for", "in",
                "while", "break", "continue", "pass", "return", "yield", "async", "await",
                "with", "try", "except", "finally", "raise", "assert", "lambda", "global",
                "nonlocal", "del", "and", "or", "not", "is", "None", "True", "False", "self",
            ]
        case .javascript, .typescript:
            return [
                "const", "let", "var", "function", "class", "extends", "implements", "interface",
                "type", "enum", "namespace", "export", "import", "from", "default", "as", "async",
                "await", "return", "if", "else", "switch", "case", "for", "of", "in", "while",
                "do", "break", "continue", "try", "catch", "finally", "throw", "new", "this",
                "super", "typeof", "instanceof", "void", "null", "undefined", "true", "false",
                "readonly", "private", "public", "protected", "static",
            ]
        case .shell:
            return [
                "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until",
                "case", "esac", "function", "return", "exit", "local", "export", "readonly",
                "set", "unset", "trap", "shift", "source", "echo", "printf", "true", "false",
            ]
        case .powershell:
            return [
                "function", "param", "if", "elseif", "else", "switch", "foreach", "for", "while",
                "do", "until", "break", "continue", "return", "try", "catch", "finally", "throw",
                "in", "begin", "process", "end", "exit", "true", "false", "null",
            ]
        case .go:
            return [
                "package", "import", "func", "type", "struct", "interface", "map", "chan", "var",
                "const", "if", "else", "switch", "case", "default", "select", "for", "range",
                "go", "defer", "return", "break", "continue", "nil", "true", "false", "make", "len",
            ]
        case .cLike:
            return [
                "include", "define", "if", "else", "switch", "case", "default", "for", "while",
                "do", "break", "continue", "return", "struct", "class", "enum", "union", "typedef",
                "namespace", "using", "template", "typename", "public", "private", "protected",
                "static", "const", "constexpr", "virtual", "override", "final", "void", "int",
                "long", "short", "char", "float", "double", "bool", "auto", "new", "delete",
                "try", "catch", "throw", "nullptr", "null", "true", "false", "this", "super",
                "val", "var", "fun", "object", "package", "import", "async", "await",
            ]
        case .sql:
            return [
                "select", "from", "where", "insert", "into", "values", "update", "set", "delete",
                "create", "table", "index", "drop", "alter", "join", "left", "right", "inner",
                "outer", "on", "group", "by", "order", "asc", "desc", "limit", "offset", "as",
                "and", "or", "not", "in", "is", "null", "distinct", "count", "coalesce", "nullif",
                "primary", "key", "foreign", "references", "default", "case", "when", "then", "else", "end",
            ]
        case .yaml, .toml:
            return ["true", "false", "null", "yes", "no"]
        case .css:
            return ["important", "media", "keyframes", "import", "from", "to", "var", "calc"]
        case .json, .markup, .diff, .plain:
            return []
        }
    }
}
