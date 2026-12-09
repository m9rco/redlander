import SwiftUI

/// Full native SwiftUI Markdown renderer supporting headings, lists, checklists,
/// blockquotes, tables, dividers, fenced code blocks with 1-tap copy, and inline styles.
struct RichMessageView: View {
    let text: String
    var isUserBubble: Bool = false

    private enum Block: Identifiable {
        case heading(id: Int, level: Int, text: String)
        case paragraph(id: Int, text: String)
        case bulletItem(id: Int, indent: Int, text: String)
        case orderedItem(id: Int, indent: Int, number: String, text: String)
        case checklistItem(id: Int, checked: Bool, text: String)
        case blockquote(id: Int, text: String)
        case divider(id: Int)
        case code(id: Int, language: String?, code: String)
        case table(id: Int, headers: [String], rows: [[String]])

        var id: Int {
            switch self {
            case let .heading(id, _, _),
                 let .paragraph(id, _),
                 let .bulletItem(id, _, _),
                 let .orderedItem(id, _, _, _),
                 let .checklistItem(id, _, _),
                 let .blockquote(id, _),
                 let .divider(id),
                 let .code(id, _, _),
                 let .table(id, _, _):
                return id
            }
        }
    }

    private var blocks: [Block] {
        Self.parseBlocks(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(blocks) { block in
                switch block {
                case let .heading(_, level, content):
                    inlineMarkdown(content)
                        .font(headingFont(level))
                        .foregroundStyle(isUserBubble ? .white : .primary)
                        .padding(.top, level <= 2 ? 4 : 2)

                case let .paragraph(_, content):
                    inlineMarkdown(content)
                        .font(.callout)
                        .foregroundStyle(isUserBubble ? .white : .primary)
                        .lineSpacing(2)

                case let .bulletItem(_, indent, content):
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•")
                            .font(.callout.weight(.bold))
                            .foregroundStyle(isUserBubble ? .white.opacity(0.85) : .accentColor)
                        inlineMarkdown(content)
                            .font(.callout)
                            .foregroundStyle(isUserBubble ? .white : .primary)
                            .lineSpacing(2)
                    }
                    .padding(.leading, CGFloat(min(indent, 3)) * 12)

                case let .orderedItem(_, indent, number, content):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(number)
                            .font(.callout.weight(.semibold).monospacedDigit())
                            .foregroundStyle(isUserBubble ? .white.opacity(0.9) : .secondary)
                        inlineMarkdown(content)
                            .font(.callout)
                            .foregroundStyle(isUserBubble ? .white : .primary)
                            .lineSpacing(2)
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
                        inlineMarkdown(content)
                            .font(.callout)
                            .foregroundStyle(isUserBubble ? .white : .primary)
                            .strikethrough(checked, color: .secondary)
                    }

                case let .blockquote(_, content):
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(isUserBubble ? Color.white.opacity(0.65) : Color.accentColor.opacity(0.65))
                            .frame(width: 3)
                        inlineMarkdown(content)
                            .font(.callout)
                            .foregroundStyle(isUserBubble ? .white.opacity(0.92) : .secondary)
                            .lineSpacing(2)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 8)
                    .background(
                        (isUserBubble ? Color.white : Color.accentColor).opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 8)
                    )

                case .divider:
                    Divider()
                        .overlay(isUserBubble ? Color.white.opacity(0.35) : nil)
                        .padding(.vertical, 2)

                case let .code(_, language, code):
                    CodeBlockCard(language: language, code: code, isUserBubble: isUserBubble)

                case let .table(_, headers, rows):
                    MarkdownTableCard(headers: headers, rows: rows, isUserBubble: isUserBubble)
                }
            }
        }
        .tint(isUserBubble ? .white.opacity(0.95) : .accentColor)
        .textSelection(.enabled)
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

    private func inlineMarkdown(_ raw: String) -> Text {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let attr = try? AttributedString(markdown: raw, options: options) {
            return Text(attr)
        }
        return Text(raw)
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

            // 2. Fenced code block (``` or ~~~)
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

            // 4. ATX Heading (# .. ####)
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
                blocks.append(.table(id: allocId(), headers: headers, rows: rows))
                continue
            }

            // 6. Blockquote (> ...)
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
                blocks.append(.blockquote(id: allocId(), text: quoteLines.joined(separator: "\n")))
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
        let allowed = CharacterSet(charactersIn: "|:- ")
        return s.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

private struct MarkdownTableCard: View {
    let headers: [String]
    let rows: [[String]]
    let isUserBubble: Bool

    private func inline(_ raw: String) -> Text {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let attr = try? AttributedString(markdown: raw, options: opts) {
            return Text(attr)
        }
        return Text(raw)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 0) {
                    ForEach(Array(headers.enumerated()), id: \.offset) { _, h in
                        inline(h)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .frame(minWidth: 96, maxWidth: 220, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                    }
                }
                .background(Color(.tertiarySystemFill))

                ForEach(Array(rows.enumerated()), id: \.offset) { rIdx, row in
                    Divider()
                    HStack(spacing: 0) {
                        ForEach(0..<max(headers.count, row.count), id: \.self) { cIdx in
                            let cell = cIdx < row.count ? row[cIdx] : ""
                            inline(cell)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .frame(minWidth: 96, maxWidth: 220, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        }
                    }
                    .background(rIdx.isMultiple(of: 2) ? Color.clear : Color.primary.opacity(0.03))
                }
            }
        }
        .background(Color(.systemBackground).opacity(isUserBubble ? 0.94 : 1.0))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }
}

private struct CodeBlockCard: View {
    let language: String?
    let code: String
    let isUserBubble: Bool

    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text((language ?? "code").uppercased())
                    .font(.caption2.weight(.semibold).monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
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

            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.caption.monospaced())
                    .foregroundStyle(.primary)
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
    }
}

/// Renders unified diff output with +/- line tinting.
struct DiffHighlightView: View {
    let diff: String

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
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
