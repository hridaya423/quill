import Foundation

public enum MarkdownBlock: Equatable, Sendable {
    case heading(Int, String)
    case paragraph(String)
    case item(depth: Int, marker: String, text: String)
    case quote(String)
    case code(language: String, text: String)
    case table(header: [String], rows: [[String]])
    case rule
}

public func markdownBlocks(_ source: String) -> [MarkdownBlock] {
    let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    var out: [MarkdownBlock] = []
    var prose: [String] = []
    var quoted: [String] = []
    var listed = false
    func flush() {
        if !prose.isEmpty { out.append(.paragraph(prose.joined(separator: "\n"))) }
        if !quoted.isEmpty { out.append(.quote(quoted.joined(separator: "\n"))) }
        prose = []
        quoted = []
    }
    func cells(_ line: String) -> [String] {
        var row = line.trimmingCharacters(in: .whitespaces)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|"), !row.hasSuffix("\\|") { row.removeLast() }
        return row.replacingOccurrences(of: "\\|", with: "\u{1}")
            .split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.replacingOccurrences(of: "\u{1}", with: "|").trimmingCharacters(in: .whitespaces) }
    }
    var i = 0
    while i < lines.count {
        let line = lines[i]
        let bare = line.trimmingCharacters(in: .whitespaces)
        if let fence = bare.prefixMatch(of: /(`{3,}|~{3,})\s*([^`]*)/) {
            flush()
            listed = false
            let mark = fence.1
            let indent = line.prefix { $0 == " " }.count
            var body: [String] = []
            i += 1
            while i < lines.count {
                let next = lines[i].trimmingCharacters(in: .whitespaces)
                if next.hasPrefix(mark), next.allSatisfy({ $0 == mark.first }) { break }
                body.append(String(lines[i].dropFirst(min(indent, lines[i].prefix { $0 == " " }.count))))
                i += 1
            }
            let language = fence.2.split(separator: " ").first.map(String.init) ?? ""
            out.append(.code(language: language, text: body.joined(separator: "\n")))
        } else if bare.isEmpty {
            flush()
        } else if let heading = bare.wholeMatch(of: /(#{1,6})\s+(.*?)(\s+#+)?/) {
            flush()
            listed = false
            out.append(.heading(heading.1.count, String(heading.2)))
        } else if bare.wholeMatch(of: /(-\s*){3,}|(\*\s*){3,}|(_\s*){3,}/) != nil {
            flush()
            listed = false
            out.append(.rule)
        } else if bare.hasPrefix(">") {
            if !prose.isEmpty { flush() }
            listed = false
            quoted.append(String(bare.dropFirst().drop { $0 == " " }))
        } else if bare.contains("|"), i + 1 < lines.count, lines[i + 1].contains("|"),
                  lines[i + 1].trimmingCharacters(in: .whitespaces).wholeMatch(of: /\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?/) != nil {
            flush()
            listed = false
            let header = cells(line)
            var rows: [[String]] = []
            i += 2
            while i < lines.count, lines[i].contains("|"), !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                let row = cells(lines[i])
                rows.append(header.indices.map { row.indices.contains($0) ? row[$0] : "" })
                i += 1
            }
            out.append(.table(header: header, rows: rows))
            continue
        } else if let item = line.wholeMatch(of: /([ \t]*)([-*+]|\d{1,9}[.)])[ \t]+(.*)/) {
            flush()
            listed = true
            let depth = item.1.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
            var marker = item.2.first?.isNumber == true ? String(item.2) : "•"
            var text = String(item.3)
            if let task = text.prefixMatch(of: /\[([ xX])\]\s+/) {
                marker = task.1 == " " ? "☐" : "☑"
                text = String(text[task.range.upperBound...])
            }
            out.append(.item(depth: depth, marker: marker, text: text))
        } else if listed, prose.isEmpty, line.first?.isWhitespace == true, case .item(let depth, let marker, let text) = out.last {
            out[out.count - 1] = .item(depth: depth, marker: marker, text: text + " " + bare)
        } else {
            if !quoted.isEmpty { flush() }
            listed = false
            prose.append(bare)
        }
        i += 1
    }
    flush()
    return out
}

public func withoutNotes(_ reply: String) -> String {
    var s = reply.replacingOccurrences(of: #"<notes>[\s\S]*?</notes>"#, with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: #"<notes>[\s\S]*$"#, with: "", options: .regularExpression)
    s = s.replacingOccurrences(of: #"<(n(o(t(e(s)?)?)?)?)?$"#, with: "", options: .regularExpression)
    return s.trimmingCharacters(in: .whitespacesAndNewlines)
}
