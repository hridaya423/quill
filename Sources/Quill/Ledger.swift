import Foundation
import QuillCore

struct TurnRecord: Codable {
    var id: String
    var at: Date
    var note: String
    var request: String
    var agent: String
    var held: [String]
    var retried: Bool
    var exchanges: [Exchange]
}

struct EventRecord: Codable {
    var at: Date
    var event: String
    var turn: String?
    var detail: String?
}

enum Ledger {
    static let dir: URL = {
        let d = ProcessInfo.processInfo.environment["QUILL_SUPPORT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Quill")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let turns = dir.appending(path: "turns.jsonl")
    static let events = dir.appending(path: "events.jsonl")

    static func append<T: Encodable>(_ value: T, to file: URL) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var data = try? encoder.encode(value) else { return }
        data.append(0x0A)
        if let h = try? FileHandle(forWritingTo: file) {
            _ = try? h.seekToEnd()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: file)
        }
    }

    static func read<T: Decodable>(_ type: T.Type, from file: URL) -> [T] {
        read(type, from: file, after: 0).records
    }

    static func read<T: Decodable>(_ type: T.Type, from file: URL, after offset: Int) -> (records: [T], end: Int) {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let h = try? FileHandle(forReadingFrom: file) else { return ([], 0) }
        defer { try? h.close() }
        let size = Int((try? h.seekToEnd()) ?? 0)
        let start = offset <= size ? offset : 0
        try? h.seek(toOffset: UInt64(start))
        let data = (try? h.readToEnd()) ?? Data()
        guard let last = data.lastIndex(of: 0x0A) else { return ([], start) }
        let whole = data[data.startIndex...last]
        let records = whole.split(separator: 0x0A).compactMap { try? decoder.decode(T.self, from: Data($0)) }
        return (records, start + whole.count)
    }

    static func event(_ name: String, turn: String? = nil, detail: String? = nil) {
        append(EventRecord(at: .now, event: name, turn: turn, detail: detail), to: events)
    }
}

@MainActor
final class VoiceKeeper {
    static let every = 5
    let vault: URL
    let ledger: URL
    var make: () -> Agent
    var onLearned: (([String]) -> Void)?
    private(set) var learned: [String] = []
    private var previous: String?
    private var distilling = false

    struct Progress: Codable {
        var offset = 0
        var wait = 0
    }

    init(vault: URL, ledger: URL = Ledger.turns, make: @escaping () -> Agent) {
        self.vault = vault
        self.ledger = ledger
        self.make = make
    }

    var url: URL { vault.appending(path: "Voice.md") }
    var mark: URL { ledger.deletingPathExtension().appendingPathExtension("read.json") }

    var progress: Progress {
        get { (try? JSONDecoder().decode(Progress.self, from: Data(contentsOf: mark))) ?? Progress() }
        set { try? JSONEncoder().encode(newValue).write(to: mark, options: .atomic) }
    }

    var notes: String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return [VoiceSection.mine, .learned, .measured].compactMap { s in
            section(s, in: text).map { "## \(s.rawValue)\n\($0)" }
        }.joined(separator: "\n\n")
    }

    nonisolated static func corpus(_ folders: [URL]) -> [String] {
        var found: [String] = []
        for folder in folders {
            let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let url = walker?.nextObject() as? URL {
                if Workspace.skipped.contains(url.lastPathComponent) {
                    walker?.skipDescendants()
                    continue
                }
                guard url.pathExtension.lowercased() == "md", !url.lastPathComponent.contains("excalidraw"), url.lastPathComponent != "Voice.md",
                      let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                found.append(text)
            }
        }
        return found
    }

    func measure(_ folders: [URL]) async -> Fingerprint {
        let (found, habits) = await Task.detached {
            let corpus = Self.corpus(folders)
            return (fingerprint(corpus), habitualTells(corpus))
        }.value
        guard Prefs.learn else { return found }
        Prefs.ownTells = habits
        let notes = folders.count == 1 ? "1 folder" : "\(folders.count) folders"
        let existing = try? String(contentsOf: url, encoding: .utf8)
        if found.words >= 150 {
            let source = "Measured from \(found.words.formatted()) words in \(notes) on \(Date.now.formatted(date: .abbreviated, time: .omitted))."
            try? voiceDocument(existing: existing, measured: describe(found), source: source).write(to: url, atomically: true, encoding: .utf8)
        } else if existing == nil {
            try? voiceDocument(existing: nil).write(to: url, atomically: true, encoding: .utf8)
        }
        Prefs.measuredAt = Date.now.timeIntervalSince1970
        return found
    }

    @discardableResult
    func distillIfDue() -> Task<Void, Never>? {
        guard !distilling else { return nil }
        let start = progress
        let (records, end) = Ledger.read(TurnRecord.self, from: ledger, after: start.offset)
        guard records.count >= max(Self.every, start.wait) else { return nil }
        let recent = records.suffix(40).flatMap(\.exchanges).filter { $0.outcome != .unreviewed }
        guard !recent.isEmpty else {
            progress = Progress(offset: end)
            return nil
        }
        distilling = true
        let voice = (try? String(contentsOf: url, encoding: .utf8)) ?? voiceDocument(existing: nil)
        let body = distillPrompt(voice: voice, exchanges: recent)
        let agent = make()
        let cwd = Ledger.dir.appending(path: "distill")
        try? FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
        return Task {
            defer {
                agent.shutdown()
                distilling = false
            }
            var reply = ""
            do {
                try await agent.prepare(cwd: cwd, readable: [])
                try await agent.send(body, file: nil, base: "", links: []) { event in
                    if case .text(let t) = event { reply += t }
                }
            } catch {
                Ledger.event("distill-failed", detail: error.localizedDescription)
            }
            guard let rules = learnedRules(from: reply) else {
                progress = Progress(offset: start.offset, wait: records.count + Self.every)
                return
            }
            let current = (try? String(contentsOf: url, encoding: .utf8)) ?? voice
            let added = addedRules(old: section(.learned, in: current), new: rules)
            try? voiceDocument(existing: current, learned: rules).write(to: url, atomically: true, encoding: .utf8)
            progress = Progress(offset: end)
            Ledger.event("distilled", detail: "\(recent.count) exchanges")
            guard !added.isEmpty else { return }
            previous = current
            learned = added
            onLearned?(added)
        }
    }

    func forget() {
        if let previous { try? previous.write(to: url, atomically: true, encoding: .utf8) }
        previous = nil
        learned = []
        onLearned?([])
    }
}
