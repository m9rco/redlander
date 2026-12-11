import CryptoKit
import SwiftUI

/// Full native SwiftUI Markdown renderer supporting headings, lists, checklists,
/// GitHub-style callout alerts, aligned + card-mode + full-screen expandable tables,
/// dividers, fenced code blocks with 1-tap copy, and inline styles.
struct RichMessageView: View {
    let text: String
    var isUserBubble: Bool = false

    private enum AlertStyle {
        case note, tip, important, warning, caution

        var title: String {
            switch self {
            case .note: return "Note"
            case .tip: return "Tip"
            case .important: return "Important"
            case .warning: return "Warning"
            case .caution: return "Caution"
            }
        }

        var icon: String {
            switch self {
            case .note: return "info.circle.fill"
            case .tip: return "lightbulb.fill"
            case .important: return "exclamationmark.bubble.fill"
            case .warning: return "exclamationmark.triangle.fill"
            case .caution: return "octagon.fill"
            }
        }

        var color: Color {
            switch self {
            case .note: return .blue
            case .tip: return .green
            case .important: return .purple
            case .warning: return .orange
            case .caution: return .red
            }
        }
    }

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case bulletItem(id: Int, indent: Int, text: String)
        case orderedItem(id: Int, indent: Int, number: String, text: String)
        case checklistItem(id: Int, checked: Bool, text: String)
        case blockquote(id: Int, alert: AlertStyle?, text: String)
        case divider(id: Int)
        case code(id: Int, language: String?, code: String)
        case table(id: Int, headers: [String], rows: [[String]], alignments: [HorizontalAlignment])
        case media(id: Int, item: InlineMediaRef)

        var id: Int {
            switch self {
            case let .heading(id, _, _),
                 let .paragraph(id, _),
                 let .bulletItem(id, _, _),
                 let .orderedItem(id, _, _, _),
                 let .checklistItem(id, _, _),
                 let .blockquote(id, _, _),
                 let .divider(id),
                 let .code(id, _, _),
                 let .table(id, _, _, _),
                 let .media(id, _):
                return id
            }
        }
    }

    // MARK: - LRU Parse & Inline Markdown Caches

    private final class ParsedMessageBox {
        let blocks: [Block]
        let extraMedia: [InlineMediaRef]
        init(blocks: [Block], extraMedia: [InlineMediaRef]) {
            self.blocks = blocks
            self.extraMedia = extraMedia
        }
    }

    private final class InlineMarkdownBox {
        let attributed: AttributedString?
        let hasLinks: Bool
        init(attributed: AttributedString?, hasLinks: Bool) {
            self.attributed = attributed
            self.hasLinks = hasLinks
        }
    }

    private static let parsedMessageCache: NSCache<NSString, ParsedMessageBox> = {
        let c = NSCache<NSString, ParsedMessageBox>()
        c.countLimit = 300
        return c
    }()

    private static let inlineMarkdownCache: NSCache<NSString, InlineMarkdownBox> = {
        let c = NSCache<NSString, InlineMarkdownBox>()
        c.countLimit = 800
        return c
    }()

    private static func hashKey(_ prefix: String, _ text: String) -> NSString {
        let digest = SHA256.hash(data: Data(text.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(prefix):\(text.utf8.count):\(hex)" as NSString
    }

    private var parsedMessage: ParsedMessageBox {
        let key = Self.hashKey("msg", text)
        if let hit = Self.parsedMessageCache.object(forKey: key) {
            return hit
        }
        let parsedBlocks = Self.parseBlocks(text)
        let alreadyInline = Set(parsedBlocks.compactMap { b -> String? in
            if case let .media(_, item) = b { return item.rawTarget }
            return nil
        })
        let extra = Self.extractMediaRefs(from: text, excluding: alreadyInline)
        let box = ParsedMessageBox(blocks: parsedBlocks, extraMedia: extra)
        Self.parsedMessageCache.setObject(box, forKey: key)
        return box
    }

    private var blocks: [Block] {
        parsedMessage.blocks
    }

    private var extraGalleryMedia: [InlineMediaRef] {
        parsedMessage.extraMedia
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(blocks) { block in
                switch block {
                case let .heading(_, level, content):
                    VStack(alignment: .leading, spacing: 4) {
                        inlineMarkdownView(content)
                            .font(headingFont(level))
                            .foregroundStyle(isUserBubble ? .white : .primary)
                        if level == 1 {
                            Divider()
                                .overlay(isUserBubble ? Color.white.opacity(0.3) : Color.primary.opacity(0.08))
                        }
                    }
                    .padding(.top, level <= 2 ? 5 : 2)

                case let .paragraph(_, content):
                    inlineMarkdownView(content)
                        .font(.callout)
                        .foregroundStyle(isUserBubble ? .white : .primary)
                        .lineSpacing(3)

                case let .bulletItem(_, indent, content):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text(indent > 0 ? "◦" : "•")
                            .font(.callout.weight(.bold))
                            .foregroundStyle(isUserBubble ? .white.opacity(0.85) : .accentColor)
                        inlineMarkdownView(content)
                            .font(.callout)
                            .foregroundStyle(isUserBubble ? .white : .primary)
                            .lineSpacing(2.5)
                    }
                    .padding(.leading, CGFloat(min(indent, 3)) * 12)

                case let .orderedItem(_, indent, number, content):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(number)
                            .font(.callout.weight(.semibold).monospacedDigit())
                            .foregroundStyle(isUserBubble ? .white.opacity(0.9) : .secondary)
                        inlineMarkdownView(content)
                            .font(.callout)
                            .foregroundStyle(isUserBubble ? .white : .primary)
                            .lineSpacing(2.5)
                    }
                    .padding(.leading, CGFloat(min(indent, 3)) * 12)

                case let .checklistItem(_, checked, content):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.subheadline)
                            .foregroundStyle(
                                isUserBubble
                                    ? .white
                                    : (checked ? .green : .secondary)
                            )
                        inlineMarkdownView(content)
                            .font(.callout)
                            .foregroundStyle(isUserBubble ? .white : .primary)
                            .strikethrough(checked, color: .secondary)
                    }

                case let .blockquote(_, alert, content):
                    let accent = isUserBubble ? Color.white.opacity(0.75) : (alert?.color ?? Color.accentColor)
                    HStack(alignment: .top, spacing: 9) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(accent)
                            .frame(width: 3)
                        VStack(alignment: .leading, spacing: 4) {
                            if let alert {
                                Label(alert.title, systemImage: alert.icon)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(accent)
                            }
                            inlineMarkdownView(content)
                                .font(.callout)
                                .foregroundStyle(isUserBubble ? .white.opacity(0.92) : .secondary)
                                .lineSpacing(2.5)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        accent.opacity(isUserBubble ? 0.14 : 0.08),
                        in: RoundedRectangle(cornerRadius: 9)
                    )

                case .divider:
                    Divider()
                        .overlay(isUserBubble ? Color.white.opacity(0.35) : nil)
                        .padding(.vertical, 3)

                case let .code(_, language, code):
                    CodeBlockCard(language: language, code: code, isUserBubble: isUserBubble)

                case let .table(_, headers, rows, alignments):
                    MarkdownTableCard(
                        headers: headers,
                        rows: rows,
                        alignments: alignments,
                        isUserBubble: isUserBubble
                    )

                case let .media(_, item):
                    InlineMediaCardView(item: item, isHero: true, isUserBubble: isUserBubble)
                }
            }

            if !extraGalleryMedia.isEmpty {
                InlineMediaGalleryStrip(items: extraGalleryMedia, isUserBubble: isUserBubble)
                    .padding(.top, 4)
            }
        }
        .tint(isUserBubble ? .white.opacity(0.95) : .accentColor)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title3.weight(.bold)
        case 2: return .headline.weight(.bold)
        case 3: return .subheadline.weight(.bold)
        default: return .callout.weight(.semibold)
        }
    }

    @ViewBuilder
    private func inlineMarkdownView(_ raw: String) -> some View {
        let rendered = Self.buildInlineMarkdown(raw, isUserBubble: isUserBubble)
        if rendered.hasLinks {
            // Avoid `.textSelection(.enabled)` on Text containing links because iOS SwiftUI
            // text-selection gestures can swallow single-tap OpenURL actions on inline links.
            rendered.text
        } else {
            rendered.text
                .textSelection(.enabled)
        }
    }

    static func renderInlineMarkdown(_ raw: String, isUserBubble: Bool = false) -> Text {
        buildInlineMarkdown(raw, isUserBubble: isUserBubble).text
    }

    private static let linkDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    private static let markdownLinkRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(([^)\s]+(?:\s+[^)]+)*)\)"#,
        options: []
    )

    /// Ensures unencoded spaces, Windows backslashes, bare host paths (`/Users/...`, `C:/...`),
    /// or non-ASCII paths inside `[label](url)` become valid `file://` / `http(s)://` URLs
    /// before `AttributedString(markdown:)` parses them.
    private static func sanitizeMarkdownLinks(_ raw: String) -> String {
        guard let regex = markdownLinkRegex else { return raw }
        let ns = raw as NSString
        let matches = regex.matches(in: raw, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return raw }

        var result = raw
        for match in matches.reversed() {
            guard match.numberOfRanges >= 3 else { continue }
            let targetRange = match.range(at: 2)
            guard let swiftRange = Range(targetRange, in: result) else { continue }
            let rawTarget = String(result[swiftRange])
            var normalized = rawTarget

            let lower = rawTarget.lowercased()
            let chars = Array(rawTarget)
            let isBareWindowsPath = chars.count >= 3
                && chars[0].isLetter
                && chars[1] == ":"
                && (chars[2] == "/" || chars[2] == "\\")
            let isBareUnixPath = rawTarget.hasPrefix("/")
                && !rawTarget.hasPrefix("//")
                && rawTarget.count > 1

            if lower.hasPrefix("file://") {
                normalized = normalized.replacingOccurrences(of: "\\", with: "/")
            } else if isBareUnixPath {
                normalized = "file://\(rawTarget)"
            } else if isBareWindowsPath {
                normalized = "file:///\(rawTarget.replacingOccurrences(of: "\\", with: "/"))"
            } else if rawTarget.hasPrefix("~/") {
                normalized = "file://\(rawTarget)"
            } else if !(lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("conversation://")) {
                continue
            }

            if URL(string: normalized) == nil {
                var allowed = CharacterSet.urlQueryAllowed
                allowed.insert(charactersIn: ":/#?&=%@+.-_~")
                if let encoded = normalized.addingPercentEncoding(withAllowedCharacters: allowed) {
                    result.replaceSubrange(swiftRange, with: encoded)
                }
            } else if normalized != rawTarget {
                result.replaceSubrange(swiftRange, with: normalized)
            }
        }
        return result
    }

    static func buildInlineMarkdown(_ raw: String, isUserBubble: Bool = false) -> (text: Text, hasLinks: Bool) {
        let cacheKey = hashKey(isUserBubble ? "u" : "a", raw)
        if let hit = inlineMarkdownCache.object(forKey: cacheKey) {
            if let attr = hit.attributed {
                return (Text(attr), hit.hasLinks)
            }
            return (Text(raw), false)
        }

        let prepared = sanitizeMarkdownLinks(raw)
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if var attr = try? AttributedString(markdown: prepared, options: options) {
            var hasLinks = false

            // Auto-link bare http(s):// URLs inside non-code runs that aren't already linked.
            if let detector = linkDetector {
                let plain = String(attr.characters)
                let nsPlain = plain as NSString
                let matches = detector.matches(
                    in: plain,
                    options: [],
                    range: NSRange(location: 0, length: nsPlain.length)
                )
                for match in matches {
                    guard let url = match.url,
                          let scheme = url.scheme?.lowercased(),
                          scheme == "http" || scheme == "https",
                          let strRange = Range(match.range, in: plain),
                          let attrStart = AttributedString.Index(strRange.lowerBound, within: attr),
                          let attrEnd = AttributedString.Index(strRange.upperBound, within: attr)
                    else {
                        continue
                    }
                    let sliceRange = attrStart..<attrEnd
                    let existing = attr[sliceRange]
                    let isCodeOrLinked = existing.runs.contains {
                        $0.link != nil || $0.inlinePresentationIntent?.contains(.code) == true
                    }
                    if !isCodeOrLinked {
                        attr[sliceRange].link = url
                    }
                }
            }

            for run in attr.runs {
                if run.inlinePresentationIntent?.contains(.code) == true {
                    attr[run.range].font = .system(.footnote, design: .monospaced)
                    attr[run.range].backgroundColor = Color.primary.opacity(0.08)
                }
                if run.link != nil {
                    hasLinks = true
                    attr[run.range].underlineStyle = .single
                    attr[run.range].foregroundColor = isUserBubble ? Color.white : Color.accentColor
                }
            }
            inlineMarkdownCache.setObject(
                InlineMarkdownBox(attributed: attr, hasLinks: hasLinks),
                forKey: cacheKey
            )
            return (Text(attr), hasLinks)
        }
        inlineMarkdownCache.setObject(InlineMarkdownBox(attributed: nil, hasLinks: false), forKey: cacheKey)
        return (Text(raw), false)
    }

    // MARK: - Block Markdown Parser

    private static func parseBlocks(_ input: String) -> [Block] {
        let lines = input.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var blocks: [Block] = []
        var nextId = 0

        func allocId() -> Int {
            defer { nextId += 1 }
            return nextId
        }

        var i = 0
        var paraBuf: [String] = []

        func flushParagraph() {
            let joined = paraBuf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                blocks.append(.paragraph(id: allocId(), text: joined))
            }
            paraBuf.removeAll()
        }

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 1. Blank line -> paragraph break
            if trimmed.isEmpty {
                flushParagraph()
                i += 1
                continue
            }

            // 2. Unwrap Antigravity ````carousel ... ```` blocks & skip <!-- slide --> comments
            if trimmed == "````carousel" || trimmed == "```carousel" || trimmed == "````" {
                flushParagraph()
                i += 1
                continue
            }
            if trimmed == "<!-- slide -->" {
                flushParagraph()
                i += 1
                continue
            }

            // 2b. Standalone Markdown image / media line: ![caption](path-or-url)
            if let mediaItem = parseStandaloneMedia(trimmed) {
                flushParagraph()
                blocks.append(.media(id: allocId(), item: mediaItem))
                i += 1
                continue
            }

            // 2c. Fenced code block (``` or ~~~)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                let fence = trimmed.hasPrefix("```") ? "```" : "~~~"
                let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(fence) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.code(id: allocId(), language: lang.isEmpty ? nil : lang, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 3. Horizontal rule (---, ***, ___)
            if isHorizontalRule(trimmed) {
                flushParagraph()
                blocks.append(.divider(id: allocId()))
                i += 1
                continue
            }

            // 4. ATX Heading (# .. ######)
            if let (level, headingText) = parseHeading(trimmed) {
                flushParagraph()
                blocks.append(.heading(id: allocId(), level: level, text: headingText))
                i += 1
                continue
            }

            // 5. Markdown Table (header + separator line)
            if trimmed.contains("|"),
               i + 1 < lines.count,
               isTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces))
            {
                flushParagraph()
                let headers = splitTableRow(trimmed)
                let alignments = parseTableAlignments(lines[i + 1].trimmingCharacters(in: .whitespaces))
                i += 2
                var rows: [[String]] = []
                while i < lines.count {
                    let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                    if rowTrimmed.isEmpty || !rowTrimmed.contains("|") {
                        break
                    }
                    rows.append(splitTableRow(rowTrimmed))
                    i += 1
                }
                blocks.append(.table(id: allocId(), headers: headers, rows: rows, alignments: alignments))
                continue
            }

            // 6. Blockquote (> ...) including GitHub Alerts (> [!NOTE], > [!WARNING], etc.)
            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quoteLines: [String] = []
                while i < lines.count {
                    let qt = lines[i].trimmingCharacters(in: .whitespaces)
                    guard qt.hasPrefix(">") else { break }
                    let body = String(qt.dropFirst()).trimmingCharacters(in: .whitespaces)
                    quoteLines.append(body)
                    i += 1
                }
                var alert: AlertStyle? = nil
                if let first = quoteLines.first {
                    if first.uppercased().hasPrefix("[!NOTE]") {
                        alert = .note
                        quoteLines[0] = String(first.dropFirst(7)).trimmingCharacters(in: .whitespaces)
                    } else if first.uppercased().hasPrefix("[!TIP]") {
                        alert = .tip
                        quoteLines[0] = String(first.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    } else if first.uppercased().hasPrefix("[!IMPORTANT]") {
                        alert = .important
                        quoteLines[0] = String(first.dropFirst(12)).trimmingCharacters(in: .whitespaces)
                    } else if first.uppercased().hasPrefix("[!WARNING]") {
                        alert = .warning
                        quoteLines[0] = String(first.dropFirst(10)).trimmingCharacters(in: .whitespaces)
                    } else if first.uppercased().hasPrefix("[!CAUTION]") {
                        alert = .caution
                        quoteLines[0] = String(first.dropFirst(10)).trimmingCharacters(in: .whitespaces)
                    }
                }
                let cleanBody = quoteLines.filter { !$0.isEmpty }.joined(separator: "\n")
                blocks.append(.blockquote(id: allocId(), alert: alert, text: cleanBody))
                continue
            }

            // 7. Task checklist (- [x] / - [ ])
            if let (checked, itemText) = parseChecklist(trimmed) {
                flushParagraph()
                blocks.append(.checklistItem(id: allocId(), checked: checked, text: itemText))
                i += 1
                continue
            }

            // 8. Unordered bullet list (- / * / •)
            if let (indent, itemText) = parseBullet(line) {
                flushParagraph()
                blocks.append(.bulletItem(id: allocId(), indent: indent, text: itemText))
                i += 1
                continue
            }

            // 9. Ordered list (1. / 2) )
            if let (indent, number, itemText) = parseOrdered(line) {
                flushParagraph()
                blocks.append(.orderedItem(id: allocId(), indent: indent, number: number, text: itemText))
                i += 1
                continue
            }

            paraBuf.append(line)
            i += 1
        }

        flushParagraph()
        return blocks.isEmpty ? [.paragraph(id: 0, text: input)] : blocks
    }

    private static let standaloneMediaRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^!\[([^\]]*)\]\(([^)]+)\)$"#,
        options: []
    )

    private static let anyMarkdownMediaRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(!?)\[([^\]]*)\]\(([^)]+)\)"#,
        options: []
    )

    private static let bareMediaPathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:file://[^\s"'`<>()\[\]]+|(?:[A-Za-z]:[/\\]|~/|/(?:Users|tmp|var|home|opt|mnt|Volumes)/)[^\s"'`<>()\[\]]+?)\.(?:png|jpe?g|gif|webp|heic|mp4|mov|m4v|webm)(?=#|\?|\s|$|[)\].,;，。])"#,
        options: [.caseInsensitive]
    )

    private static func parseStandaloneMedia(_ trimmed: String) -> InlineMediaRef? {
        guard trimmed.hasPrefix("!["),
              let regex = standaloneMediaRegex
        else { return nil }
        let ns = trimmed as NSString
        guard let m = regex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 3
        else { return nil }
        let alt = ns.substring(with: m.range(at: 1))
        let target = ns.substring(with: m.range(at: 2))
        return InlineMediaRef.from(rawTarget: target, caption: alt, forceImage: true)
    }

    /// Public helper used by tool step groups to surface viewed/generated images inline.
    static func extractAllMediaRefs(from text: String, maxCount: Int = 24) -> [InlineMediaRef] {
        extractMediaRefs(from: text, excluding: [], maxCount: maxCount)
    }

    /// Extracts deduplicated image & video references (from Markdown links, inline images, and host paths)
    /// so every screenshot or recording referenced in a message renders as a tappable inline preview card.
    private static func extractMediaRefs(
        from text: String,
        excluding: Set<String>,
        maxCount: Int = 24
    ) -> [InlineMediaRef] {
        var out: [InlineMediaRef] = []
        var seenKeys = Set<String>()

        func normalizeKey(_ item: InlineMediaRef) -> String {
            switch item.source {
            case let .hostPath(p): return "host:\(p.replacingOccurrences(of: "\\", with: "/").lowercased())"
            case let .webURL(u): return "web:\(u.absoluteString.lowercased())"
            }
        }

        func appendIfNew(_ item: InlineMediaRef) {
            guard out.count < maxCount else { return }
            guard !excluding.contains(item.rawTarget) else { return }
            let key = normalizeKey(item)
            if seenKeys.insert(key).inserted {
                out.append(item)
            }
        }

        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)

        if let mdRegex = anyMarkdownMediaRegex {
            for m in mdRegex.matches(in: text, range: fullRange) where m.numberOfRanges >= 4 {
                let isBang = ns.substring(with: m.range(at: 1)) == "!"
                let label = ns.substring(with: m.range(at: 2))
                let target = ns.substring(with: m.range(at: 3))
                if let item = InlineMediaRef.from(rawTarget: target, caption: label, forceImage: isBang) {
                    appendIfNew(item)
                }
            }
        }

        if let bareRegex = bareMediaPathRegex {
            for m in bareRegex.matches(in: text, range: fullRange) {
                let raw = ns.substring(with: m.range)
                if let item = InlineMediaRef.from(rawTarget: raw) {
                    appendIfNew(item)
                }
            }
        }

        return out
    }

    private static func isHorizontalRule(_ s: String) -> Bool {
        let stripped = s.replacingOccurrences(of: " ", with: "")
        guard stripped.count >= 3 else { return false }
        return stripped.allSatisfy({ $0 == "-" })
            || stripped.allSatisfy({ $0 == "*" })
            || stripped.allSatisfy({ $0 == "_" })
    }

    private static func parseHeading(_ s: String) -> (Int, String)? {
        var level = 0
        for ch in s {
            if ch == "#" { level += 1 } else { break }
        }
        guard (1...6).contains(level) else { return nil }
        let rest = s.dropFirst(level)
        guard rest.first == " " else { return nil }
        return (level, String(rest).trimmingCharacters(in: .whitespaces))
    }

    private static func parseChecklist(_ trimmed: String) -> (Bool, String)? {
        for prefix in ["- [x] ", "- [X] ", "* [x] ", "* [X] "] {
            if trimmed.hasPrefix(prefix) {
                return (true, String(trimmed.dropFirst(prefix.count)))
            }
        }
        for prefix in ["- [ ] ", "* [ ] "] {
            if trimmed.hasPrefix(prefix) {
                return (false, String(trimmed.dropFirst(prefix.count)))
            }
        }
        return nil
    }

    private static func parseBullet(_ line: String) -> (Int, String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" }).count
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for prefix in ["- ", "* ", "• "] {
            if trimmed.hasPrefix(prefix) {
                return (leadingSpaces / 2, String(trimmed.dropFirst(prefix.count)))
            }
        }
        return nil
    }

    private static func parseOrdered(_ line: String) -> (Int, String, String)? {
        let leadingSpaces = line.prefix(while: { $0 == " " || $0 == "\t" }).count
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.prefix(while: { $0.isNumber })
        guard !digits.isEmpty else { return nil }
        let after = trimmed.dropFirst(digits.count)
        guard after.hasPrefix(". ") || after.hasPrefix(") ") else { return nil }
        let body = String(after.dropFirst(2))
        return (leadingSpaces / 2, "\(digits).", body)
    }

    private static func isTableSeparator(_ s: String) -> Bool {
        guard s.contains("|"), s.contains("-") else { return false }
        let allowed = CharacterSet(charactersIn: "|:- \t")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func parseTableAlignments(_ line: String) -> [HorizontalAlignment] {
        splitTableRow(line).map { cell in
            let c = cell.trimmingCharacters(in: .whitespaces)
            let left = c.hasPrefix(":")
            let right = c.hasSuffix(":")
            if left && right { return .center }
            if right { return .trailing }
            return .leading
        }
    }

    /// Splits a Markdown table row while properly respecting escaped pipes `\|`.
    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|"), !s.hasSuffix("\\|") { s.removeLast() }

        var cells: [String] = []
        var cur = ""
        var escaped = false
        for ch in s {
            if escaped {
                cur.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                cells.append(cur.trimmingCharacters(in: .whitespaces))
                cur = ""
            } else {
                cur.append(ch)
            }
        }
        if escaped { cur.append("\\") }
        cells.append(cur.trimmingCharacters(in: .whitespaces))
        return cells
    }
}

// MARK: - Responsive Markdown Table (Aligned Grid + Mobile Card View + Full-Screen Sheet)

private struct MarkdownTableCard: View {
    @Environment(\.openURL) private var openURL
    let headers: [String]
    let rows: [[String]]
    let alignments: [HorizontalAlignment]
    let isUserBubble: Bool

    @State private var useCardMode: Bool
    @State private var showFullScreen = false
    @State private var copied = false

    init(headers: [String], rows: [[String]], alignments: [HorizontalAlignment], isUserBubble: Bool) {
        self.headers = headers
        self.rows = rows
        self.alignments = alignments
        self.isUserBubble = isUserBubble
        // Wide tables (>3 columns) stay crystal clear in grid with horizontal scroll,
        // and users can toggle stacked Card Mode or Full-Screen Sheet with 1 tap!
        _useCardMode = State(initialValue: false)
    }

    private var colCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    /// Computes consistent per-column widths across header + all rows so every column aligns
    /// vertically and CJK/long text wraps cleanly without ever being cut off.
    private var columnWidths: [CGFloat] {
        let count = colCount
        guard count > 0 else { return [] }
        return (0..<count).map { cIdx in
            var maxVisualLen: CGFloat = 0
            if cIdx < headers.count {
                maxVisualLen = max(maxVisualLen, Self.visualWidthScore(headers[cIdx]))
            }
            for row in rows where cIdx < row.count {
                maxVisualLen = max(maxVisualLen, Self.visualWidthScore(row[cIdx]))
            }
            let estimated = maxVisualLen * 7.4 + 22
            return min(230, max(92, estimated))
        }
    }

    /// Estimates visible character width (counting CJK wide glyphs as 1.9x and stripping markdown markers).
    private static func visualWidthScore(_ raw: String) -> CGFloat {
        let stripped = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
        var score: CGFloat = 0
        for scalar in stripped.unicodeScalars {
            if scalar.value >= 0x2E80 {
                score += 1.9
            } else {
                score += 1.0
            }
        }
        return score
    }

    private func alignment(at index: Int) -> Alignment {
        guard index < alignments.count else { return .topLeading }
        switch alignments[index] {
        case .center: return .top
        case .trailing: return .topTrailing
        default: return .topLeading
        }
    }

    private var markdownSource: String {
        var lines: [String] = []
        lines.append("| " + headers.joined(separator: " | ") + " |")
        lines.append("| " + headers.map { _ in "---" }.joined(separator: " | ") + " |")
        for row in rows {
            lines.append("| " + row.joined(separator: " | ") + " |")
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Compact Table Toolbar: Grid/Cards toggle + Fullscreen + Copy
            HStack(spacing: 8) {
                Label("\(colCount) × \(rows.count)", systemImage: "tablecells")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)

                Spacer()

                Button {
                    Haptics.selection()
                    withAnimation(.easeInOut(duration: 0.18)) {
                        useCardMode.toggle()
                    }
                } label: {
                    Label(useCardMode ? "Table" : "Cards", systemImage: useCardMode ? "tablecells" : "rectangle.grid.1x2")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Button {
                    Haptics.impact(.light)
                    showFullScreen = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand Table Full Screen")

                Button {
                    UIPasteboard.general.string = markdownSource
                    Haptics.notify(.success)
                    withAnimation { copied = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        withAnimation { copied = false }
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? .green : .secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy Table")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill))

            Divider()

            if useCardMode {
                stackedCardsBody
            } else {
                alignedGridBody(widths: columnWidths, font: .caption)
            }
        }
        .background(Color(.systemBackground).opacity(isUserBubble ? 0.96 : 1.0))
        .clipShape(RoundedRectangle(cornerRadius: 11))
        .overlay(
            RoundedRectangle(cornerRadius: 11)
                .stroke(Color.primary.opacity(0.11), lineWidth: 1)
        )
        .sheet(isPresented: $showFullScreen) {
            NavigationStack {
                ScrollView([.horizontal, .vertical], showsIndicators: true) {
                    alignedGridBody(
                        widths: columnWidths.map { max($0 * 1.15, 110) },
                        font: .footnote
                    )
                    .padding(14)
                }
                .background(Color(.systemGroupedBackground))
                .navigationTitle("Table (\(colCount) cols × \(rows.count) rows)")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            UIPasteboard.general.string = markdownSource
                            Haptics.notify(.success)
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showFullScreen = false }
                    }
                }
            }
            .presentationDetents([.large])
            .presentationDragIndicator(.visible)
            .environment(\.openURL, openURL)
        }
    }

    private func alignedGridBody(widths: [CGFloat], font: Font) -> some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                // Header row
                HStack(alignment: .top, spacing: 0) {
                    ForEach(0..<colCount, id: \.self) { cIdx in
                        let h = cIdx < headers.count ? headers[cIdx] : ""
                        RichMessageView.renderInlineMarkdown(h)
                            .font(font.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: widths[cIdx], alignment: alignment(at: cIdx))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                        if cIdx < colCount - 1 {
                            Divider()
                        }
                    }
                }
                .background(Color(.secondarySystemBackground))

                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    Divider()
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(0..<colCount, id: \.self) { cIdx in
                            let cell = cIdx < row.count ? row[cIdx] : ""
                            RichMessageView.renderInlineMarkdown(cell)
                                .font(font)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: widths[cIdx], alignment: alignment(at: cIdx))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                            if cIdx < colCount - 1 {
                                Divider()
                            }
                        }
                    }
                    .background(rIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.025))
                }
            }
            .background(Color(.systemBackground))
        }
    }

    /// Mobile-friendly key/value card layout where 100% of every cell fits without horizontal scroll.
    private var stackedCardsBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(0..<colCount, id: \.self) { cIdx in
                        let header = cIdx < headers.count ? headers[cIdx] : "Column \(cIdx + 1)"
                        let value = cIdx < row.count ? row[cIdx] : ""
                        if cIdx == 0 {
                            RichMessageView.renderInlineMarkdown(value.isEmpty ? "—" : value)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            HStack(alignment: .top, spacing: 8) {
                                Text(header)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 68, alignment: .leading)
                                RichMessageView.renderInlineMarkdown(value.isEmpty ? "—" : value)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    rIdx.isMultiple(of: 2)
                        ? Color(.secondarySystemBackground).opacity(0.65)
                        : Color(.tertiarySystemBackground),
                    in: RoundedRectangle(cornerRadius: 8)
                )
            }
        }
        .padding(8)
    }
}

private struct CodeBlockCard: View {
    let language: String?
    let code: String
    let isUserBubble: Bool

    @State private var copied = false
    @State private var showFullScreen = false

    private var resolvedLanguage: SyntaxHighlighter.Language {
        SyntaxHighlighter.Language.resolve(hint: language)
    }

    private var displayTag: String {
        if let language, !language.trimmingCharacters(in: .whitespaces).isEmpty {
            return language.uppercased()
        }
        return resolvedLanguage.displayLabel
    }

    private var highlighted: AttributedString {
        SyntaxHighlighter.highlight(code, language: language)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Circle()
                    .fill(resolvedLanguage.badgeColor)
                    .frame(width: 7, height: 7)
                Text(displayTag)
                    .font(.caption2.weight(.semibold).monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Haptics.impact(.light)
                    showFullScreen = true
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand Code Full Screen")

                Button {
                    UIPasteboard.general.string = code
                    Haptics.notify(.success)
                    withAnimation(.spring(duration: 0.2)) {
                        copied = true
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
                        withAnimation { copied = false }
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? .green : .secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(.tertiarySystemFill))

            ScrollView(.horizontal, showsIndicators: true) {
                Text(highlighted)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(.primary)
                    .lineSpacing(2)
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(Color(.systemBackground).opacity(isUserBubble ? 0.94 : 1.0))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
        .sheet(isPresented: $showFullScreen) {
            FullScreenCodeSheet(title: displayTag, code: code, language: resolvedLanguage)
        }
    }
}

private struct FullScreenCodeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let code: String
    let language: SyntaxHighlighter.Language

    @State private var wrapLines = false
    @State private var copied = false

    var body: some View {
        let lines = code.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let styled = SyntaxHighlighter.highlightLines(lines, language: language)

        let bodyList = ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 1) {
                ForEach(Array(styled.enumerated()), id: \.offset) { idx, attr in
                    HStack(alignment: .top, spacing: 10) {
                        Text("\(idx + 1)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 32, alignment: .trailing)
                            .padding(.leading, 8)
                        Text(attr)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: !wrapLines, vertical: true)
                            .padding(.trailing, 12)
                    }
                    .padding(.vertical, 1.5)
                }
            }
            .padding(.vertical, 10)
        }

        return NavigationStack {
            Group {
                if wrapLines {
                    bodyList
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        bodyList.frame(minWidth: UIScreen.main.bounds.width)
                    }
                }
            }
            .background(Color(.systemBackground))
            .navigationTitle("\(title) (\(lines.count) lines)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        UIPasteboard.general.string = code
                        Haptics.notify(.success)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        Haptics.selection()
                        wrapLines.toggle()
                    } label: {
                        Image(systemName: wrapLines ? "arrow.right.to.line" : "text.alignleft")
                    }
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

/// Renders unified diff output with +/- line tinting.
struct DiffHighlightView: View {
    let diff: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(diff.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.caption2.monospaced())
                        .foregroundStyle(lineColor(line))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(lineBackground(line))
                }
            }
            .padding(.vertical, 6)
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private func lineColor(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return .green }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return .red }
        if line.hasPrefix("@@") || line.hasPrefix("---") || line.hasPrefix("+++") { return .blue }
        return .primary
    }

    private func lineBackground(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") { return Color.green.opacity(0.10) }
        if line.hasPrefix("-") && !line.hasPrefix("---") { return Color.red.opacity(0.10) }
        if line.hasPrefix("@@") { return Color.blue.opacity(0.08) }
        return Color.clear
    }
}

/// Animated 3-dot pulse shown while an agent run is active.
struct TypingIndicatorView: View {
    let tint: Color
    let label: String

    @State private var phase = 0

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { idx in
                    Circle()
                        .fill(tint)
                        .frame(width: 6, height: 6)
                        .scaleEffect(phase == idx ? 1.3 : 0.75)
                        .opacity(phase == idx ? 1.0 : 0.45)
                }
            }
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(tint.opacity(0.10), in: Capsule())
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 320_000_000)
                withAnimation(.easeInOut(duration: 0.25)) {
                    phase = (phase + 1) % 3
                }
            }
        }
    }
}

// MARK: - Inline Media Gallery & Image/Video Cards

struct InlineMediaGalleryStrip: View {
    let items: [InlineMediaRef]
    let isUserBubble: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if items.count > 1 {
                let imgCount = items.filter { $0.kind == .image }.count
                let vidCount = items.filter { $0.kind == .video }.count
                let summary: String = {
                    if imgCount > 0 && vidCount > 0 { return "\(imgCount) images · \(vidCount) videos" }
                    if vidCount > 0 { return "\(vidCount) videos" }
                    return "\(imgCount) images"
                }()
                HStack(spacing: 5) {
                    Image(systemName: vidCount > 0 ? "photo.stack.fill" : "photo.on.rectangle.angled")
                        .font(.caption2)
                    Text(summary)
                        .font(.caption2.weight(.semibold))
                    Spacer()
                    Text("Tap to view")
                        .font(.caption2)
                        .opacity(0.75)
                }
                .foregroundStyle(isUserBubble ? Color.white.opacity(0.85) : Color.secondary)
            }

            if items.count == 1, let single = items.first {
                InlineMediaCardView(item: single, isHero: true, isUserBubble: isUserBubble)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(items) { item in
                            InlineMediaCardView(item: item, isHero: false, isUserBubble: isUserBubble)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
    }
}

struct InlineMediaCardView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.openURL) private var openURL

    let item: InlineMediaRef
    let isHero: Bool
    let isUserBubble: Bool

    @State private var hostImage: UIImage?
    @State private var isLoading = false
    @State private var loadFailed = false

    private var cardWidth: CGFloat? { isHero ? nil : 210 }
    private var cardHeight: CGFloat { isHero ? 220 : 126 }

    private var openableURL: URL? {
        switch item.source {
        case let .webURL(u):
            return u
        case let .hostPath(p):
            let norm = p.replacingOccurrences(of: "\\", with: "/")
            let posix = norm.hasPrefix("/") ? norm : "/\(norm)"
            return URL(fileURLWithPath: posix)
        }
    }

    var body: some View {
        Button {
            Haptics.impact(.light)
            if let url = openableURL {
                openURL(url)
            }
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    if item.kind == .video {
                        videoCardContent
                    } else {
                        imageCardContent
                    }
                }
                .frame(maxWidth: isHero ? .infinity : cardWidth)
                .frame(width: cardWidth, height: cardHeight)
                .clipped()

                HStack(spacing: 6) {
                    Image(systemName: item.kind == .video ? "film.fill" : "photo.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(item.kind == .video ? Color.orange : Color.accentColor)
                    Text(item.caption.isEmpty || item.caption == item.filename ? item.filename : item.caption)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: item.kind == .video ? "play.circle.fill" : "arrow.up.left.and.arrow.down.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color(.tertiarySystemBackground))
            }
            .frame(maxWidth: isHero ? .infinity : cardWidth)
            .frame(width: cardWidth)
            .background(Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.primary.opacity(0.12), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        // Re-run whenever connection transitions to `.connected` so cached messages load immediately.
        .task(id: "\(item.rawTarget)|\(store.connectionState.isConnected)") {
            await loadThumbnailIfNeeded()
        }
    }

    @ViewBuilder
    private var imageCardContent: some View {
        switch item.source {
        case .hostPath:
            if let img = hostImage {
                if isHero {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.05))
                } else {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.black.opacity(0.06))
                }
            } else if isLoading {
                ZStack {
                    Color(.secondarySystemBackground)
                    ProgressView()
                }
            } else {
                ZStack {
                    Color(.secondarySystemBackground)
                    VStack(spacing: 6) {
                        Image(systemName: loadFailed ? "photo.badge.exclamationmark" : "photo")
                            .font(.title3)
                            .foregroundStyle(.secondary)
                        Text(loadFailed ? "Tap to open image" : item.filename)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 8)
                    }
                }
            }

        case let .webURL(url):
            AsyncImage(url: url) { phase in
                switch phase {
                case let .success(image):
                    image
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failure:
                    ZStack {
                        Color(.secondarySystemBackground)
                        VStack(spacing: 5) {
                            Image(systemName: "photo.badge.exclamationmark")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                            Text("Tap to open")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                default:
                    ZStack {
                        Color(.secondarySystemBackground)
                        ProgressView()
                    }
                }
            }
        }
    }

    private var videoCardContent: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.11, green: 0.13, blue: 0.18), Color(red: 0.05, green: 0.06, blue: 0.09)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: 48, height: 48)
                    Image(systemName: "play.fill")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.white)
                        .offset(x: 2)
                }
                Text("Tap to stream & play")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.8))
            }

            VStack {
                HStack {
                    Label("VIDEO", systemImage: "video.fill")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.orange.opacity(0.85), in: Capsule())
                    Spacer()
                }
                Spacer()
            }
            .padding(8)
        }
    }

    private func loadThumbnailIfNeeded() async {
        guard item.kind == .image, case let .hostPath(path) = item.source else { return }
        if hostImage != nil { return }
        if let scope = store.activeHost?.id.uuidString,
           let cached = RemoteMediaCache.shared.image(hostScope: scope, path: path, variant: "full")
               ?? RemoteMediaCache.shared.image(hostScope: scope, path: path, variant: "thumb-480")
        {
            hostImage = cached
            return
        }
        guard store.connectionState.isConnected else { return }
        isLoading = true
        loadFailed = false
        do {
            hostImage = try await store.fetchRemoteImage(path: path, thumbnailMaxPx: 480)
        } catch {
            loadFailed = true
        }
        isLoading = false
    }
}
