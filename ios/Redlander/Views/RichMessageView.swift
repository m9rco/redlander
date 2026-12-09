import SwiftUI

/// Renders Markdown prose alongside syntax-framed fenced code blocks with one-tap copy.
struct RichMessageView: View {
    let text: String
    var isUserBubble: Bool = false

    private enum Segment: Identifiable {
        case prose(id: Int, text: String)
        case code(id: Int, language: String?, code: String)

        var id: Int {
            switch self {
            case let .prose(id, _), let .code(id, _, _): return id
            }
        }
    }

    private var segments: [Segment] {
        Self.parseSegments(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(segments) { segment in
                switch segment {
                case let .prose(_, content):
                    Text(LocalizedStringKey(content))
                        .font(.callout)
                        .foregroundStyle(isUserBubble ? .white : .primary)
                        .tint(isUserBubble ? .white.opacity(0.95) : .accentColor)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                case let .code(_, language, code):
                    CodeBlockCard(language: language, code: code, isUserBubble: isUserBubble)
                }
            }
        }
    }

    private static func parseSegments(_ input: String) -> [Segment] {
        let lines = input.components(separatedBy: "\n")
        var result: [Segment] = []
        var proseLines: [String] = []
        var codeLines: [String] = []
        var inCode = false
        var codeLang: String?
        var nextId = 0

        func flushProse() {
            let joined = proseLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                result.append(.prose(id: nextId, text: joined))
                nextId += 1
            }
            proseLines.removeAll()
        }

        func flushCode() {
            let joined = codeLines.joined(separator: "\n")
            result.append(.code(id: nextId, language: codeLang, code: joined))
            nextId += 1
            codeLines.removeAll()
            codeLang = nil
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    flushCode()
                    inCode = false
                } else {
                    flushProse()
                    let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                    codeLang = lang.isEmpty ? nil : lang
                    inCode = true
                }
            } else if inCode {
                codeLines.append(line)
            } else {
                proseLines.append(line)
            }
        }

        if inCode {
            flushCode()
        } else {
            flushProse()
        }

        if result.isEmpty {
            return [.prose(id: 0, text: input)]
        }
        return result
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
                    .foregroundStyle(isUserBubble ? .primary : .primary)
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
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return .green
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return .red
        }
        if line.hasPrefix("@@") || line.hasPrefix("---") || line.hasPrefix("+++") {
            return .blue
        }
        return .primary
    }

    private func lineBackground(_ line: String) -> Color {
        if line.hasPrefix("+") && !line.hasPrefix("+++") {
            return Color.green.opacity(0.10)
        }
        if line.hasPrefix("-") && !line.hasPrefix("---") {
            return Color.red.opacity(0.10)
        }
        if line.hasPrefix("@@") {
            return Color.blue.opacity(0.08)
        }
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
