import Foundation

public struct Hunk: Equatable, Sendable, Identifiable {
    public var id: Int
    public var turn: Int
    public var range: NSRange
    public var old: String
    public var new: String
    public var flags: [String]
    public var touched: Bool
    public var by: String?
    public var versions: [Version] = []
    public var shown = 0
}

public struct Version: Equatable, Sendable {
    public var by: String
    public var text: String

    public init(by: String, text: String) {
        self.by = by
        self.text = text
    }
}

public struct Review: Equatable, Sendable {
    public private(set) var hunks: [Hunk] = []
    private var serial = 0

    public init() {}

    public var isEmpty: Bool { hunks.isEmpty }

    public func hunk(_ id: Int) -> Hunk? {
        hunks.first { $0.id == id }
    }

    public func turn(_ turn: Int) -> [Hunk] {
        hunks.filter { $0.turn == turn }
    }

    public mutating func agent(_ r: NSRange, before: NSString, after: NSString, turn: Int, flags: [String] = [], by: String? = nil) {
        let delta = after.length - before.length
        let lo0 = r.location, hi0 = NSMaxRange(r)
        var touching: [Hunk] = [], rest: [Hunk] = []
        for h in hunks {
            if h.range.location <= hi0 && NSMaxRange(h.range) >= lo0 { touching.append(h) } else { rest.append(h) }
        }
        touching.sort { $0.range.location < $1.range.location }
        let lo = min(lo0, touching.first?.range.location ?? lo0)
        let hi = max(hi0, touching.map { NSMaxRange($0.range) }.max() ?? hi0)
        var old = "", at = lo
        for h in touching {
            if h.range.location > at { old += before.substring(with: NSRange(location: at, length: h.range.location - at)) }
            old += h.old
            at = max(at, NSMaxRange(h.range))
        }
        if hi > at { old += before.substring(with: NSRange(location: at, length: hi - at)) }
        let range = NSRange(location: lo, length: hi - lo + delta)
        let new = after.substring(with: range)
        hunks = rest.map { h in
            var h = h
            if h.range.location > hi0 { h.range.location += delta }
            return h
        }
        if old != new {
            serial += 1
            let marks = Array(Set(touching.flatMap(\.flags) + flags)).sorted()
            hunks.append(Hunk(id: serial, turn: turn, range: range, old: old, new: new, flags: marks, touched: false, by: by ?? touching.first?.by))
        }
        hunks.sort { $0.range.location < $1.range.location }
    }

    @discardableResult
    public mutating func user(_ r: NSRange, length n: Int) -> [Hunk] {
        let delta = n - r.length
        let lo0 = r.location, hi0 = NSMaxRange(r)
        var crossed: [Hunk] = []
        hunks = hunks.compactMap { h in
            var h = h
            let hlo = h.range.location, hhi = NSMaxRange(h.range)
            if hi0 <= hlo {
                h.range.location += delta
                return h
            }
            if lo0 >= hhi { return h }
            if lo0 >= hlo, hi0 <= hhi {
                h.range.length += delta
                h.touched = true
                h.versions = []
                return h
            }
            crossed.append(h)
            return nil
        }
        return crossed
    }

    public mutating func offer(_ r: NSRange, in doc: NSString, _ versions: [Version]) {
        guard let near = hunks.first(where: { $0.range.location <= NSMaxRange(r) && NSMaxRange($0.range) >= r.location }) else { return }
        agent(r, before: doc, after: doc, turn: near.turn, by: versions[0].by)
        guard let i = hunks.firstIndex(where: { $0.range.location <= r.location && NSMaxRange($0.range) >= NSMaxRange(r) }) else { return }
        let h = hunks[i]
        let head = doc.substring(with: NSRange(location: h.range.location, length: r.location - h.range.location))
        let tail = doc.substring(with: NSRange(location: NSMaxRange(r), length: NSMaxRange(h.range) - NSMaxRange(r)))
        hunks[i].versions = versions.map { Version(by: $0.by, text: head + $0.text + tail) }
        hunks[i].shown = 0
    }

    public mutating func credit(_ r: NSRange, to by: String) {
        for i in hunks.indices where hunks[i].range.location <= NSMaxRange(r) && NSMaxRange(hunks[i].range) >= r.location {
            hunks[i].by = by
        }
    }

    public mutating func flip(_ id: Int, to k: Int) -> Change? {
        guard let i = hunks.firstIndex(where: { $0.id == id }), hunks[i].versions.indices.contains(k), k != hunks[i].shown else { return nil }
        let h = hunks[i], v = h.versions[k]
        let delta = v.text.utf16.count - h.range.length
        for j in hunks.indices where j != i && hunks[j].range.location >= NSMaxRange(h.range) { hunks[j].range.location += delta }
        hunks[i].range.length += delta
        hunks[i].new = v.text
        hunks[i].by = v.by
        hunks[i].shown = k
        return Change(range: h.range, text: v.text)
    }

    public mutating func remove(_ id: Int) -> Hunk? {
        guard let i = hunks.firstIndex(where: { $0.id == id }) else { return nil }
        return hunks.remove(at: i)
    }

    public func accepted(_ text: String) -> String {
        guard !hunks.isEmpty else { return text }
        let s = NSMutableString(string: text)
        for h in hunks.sorted(by: { $0.range.location > $1.range.location }) where NSMaxRange(h.range) <= s.length {
            s.replaceCharacters(in: h.range, with: h.old)
        }
        return s as String
    }
}

private let blank = try! NSRegularExpression(pattern: "(?:\r?\n){2,}")

public func paragraphs(_ text: String) -> [String] {
    text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n\n")
}

public func paragraph(around r: NSRange, in doc: NSString) -> NSRange {
    let s = doc as String
    let lo = blank.matches(in: s, range: NSRange(location: 0, length: r.location)).last.map { NSMaxRange($0.range) } ?? 0
    let tail = NSMaxRange(r)
    let hi = blank.firstMatch(in: s, range: NSRange(location: tail, length: doc.length - tail))?.range.location ?? doc.length
    return NSRange(location: lo, length: max(0, hi - lo))
}

public func exchange(_ h: Hunk, request: String, outcome: Outcome, in doc: NSString, at r: NSRange) -> Exchange {
    let p = paragraph(around: r, in: doc)
    let prefix = doc.substring(with: NSRange(location: p.location, length: r.location - p.location))
    let suffix = doc.substring(with: NSRange(location: NSMaxRange(r), length: NSMaxRange(p) - NSMaxRange(r)))
    return Exchange(request: request, before: prefix + h.old + suffix, proposed: prefix + h.new + suffix,
                    final: prefix + doc.substring(with: r) + suffix, outcome: outcome)
}
