import AppKit
import CoreServices
import Observation
import QuillCore
import UniformTypeIdentifiers

enum Phase: Equatable {
    case idle
    case listening(String)
    case thinking(String, words: String)
    case applying(Int)
    case said(String)
    case done(Int)
    case decided(String)
    case failed(String)
}

struct Mention: Hashable, Identifiable {
    var url: URL
    var insert: String
    var folder: Bool
    var id: URL { url }
}

struct Note: Identifiable, Hashable {
    var url: URL
    var modified: Date
    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
}

struct Dropped: Equatable {
    var name: String
    var mime: String
    var data: String?
    var text: String?
}

struct Hit: Identifiable, Equatable, Sendable {
    var note: Note
    var snippet: String?
    var id: URL { note.url }
}

actor SearchIndex {
    private var cache: [URL: (modified: Date, text: String)] = [:]
    private(set) var reads = 0

    static func titled(_ query: String, in notes: [Note]) -> [Hit] {
        let lower = query.lowercased()
        return notes.filter { $0.title.localizedStandardContains(query) }
            .sorted { a, b in
                let pa = a.title.lowercased().hasPrefix(lower), pb = b.title.lowercased().hasPrefix(lower)
                return pa != pb ? pa : a.modified > b.modified
            }
            .map { Hit(note: $0) }
    }

    func hits(_ query: String, in notes: [Note]) -> [Hit] {
        var found: [Hit] = []
        for note in notes.sorted(by: { $0.modified > $1.modified }) {
            if Task.isCancelled { break }
            if note.title.localizedStandardContains(query) { continue }
            guard let snippet = Self.snippet(query, in: text(of: note)) else { continue }
            found.append(Hit(note: note, snippet: snippet))
        }
        return found
    }

    private func text(of note: Note) -> String {
        if let known = cache[note.url], known.modified == note.modified { return known.text }
        reads += 1
        var text = ""
        if let handle = try? FileHandle(forReadingFrom: note.url) {
            text = String(decoding: (try? handle.read(upToCount: 2_000_000)) ?? Data(), as: UTF8.self)
            try? handle.close()
        }
        cache[note.url] = (note.modified, text)
        return text
    }

    static func snippet(_ query: String, in text: String) -> String? {
        guard text.localizedStandardContains(query) else { return nil }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = String(raw).replacingOccurrences(of: #"^\s*(#{1,6}\s+|>\s*|[-*+]\s+(\[[ xX]\]\s+)?|\d+[.)]\s+)"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\*\*|__|`|=="#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespaces)
            guard let match = line.localizedStandardRange(of: query) else { continue }
            var start = line.index(match.lowerBound, offsetBy: -22, limitedBy: line.startIndex) ?? line.startIndex
            if start != line.startIndex, let space = line[start..<match.lowerBound].firstIndex(of: " ") { start = line.index(after: space) }
            var end = line.index(match.upperBound, offsetBy: 52, limitedBy: line.endIndex) ?? line.endIndex
            if end != line.endIndex, let space = line[match.upperBound..<end].lastIndex(of: " ") { end = space }
            return (start == line.startIndex ? "" : "…") + line[start..<end] + (end == line.endIndex ? "" : "…")
        }
        return nil
    }
}

struct Line: Identifiable, Equatable {
    var id = UUID()
    var words: String
    var reply: String
    var failed = false
    var quote: String?
}

struct Reads: Equatable {
    enum Place: Equatable {
        case selection(NSRange), paragraph(NSRange), note
    }

    var place: Place
    var links: [URL]
    var hosts: [String] { links.compactMap(Links.site) }

    var range: NSRange? {
        switch place {
        case .selection(let r), .paragraph(let r): r
        case .note: nil
        }
    }
}

struct Asked {
    var id = UUID().uuidString
    var note: String
    var request: String
    var agent: String
    var held: [String] = []
    var retried = false
    var exchanges: [Exchange] = []
}

@MainActor
@Observable
final class Workspace {
    static let desks = Ledger.dir.appending(path: "desk")
    let desk: URL
    nonisolated static let skipped: Set<String> = ["node_modules", "build", "dist", "target", "Pods", "DerivedData", "vendor", "__pycache__", "venv"]

    var vault: URL
    let home: Bool
    @ObservationIgnored let voiceHome: () -> URL
    var notes: [Note] = [] {
        didSet { editor?.titles(notes.map(\.title)) }
    }
    @ObservationIgnored private var scanning = false
    @ObservationIgnored private var rescan = false
    var current: URL?
    var phase: Phase = .idle {
        didSet {
            remedy = nil
            recovery = .none
        }
    }
    var level: Float = 0
    var margin: [MarginNote] = []
    var review = Review()
    var transcript: [URL: [Line]] = [:]
    var installed: [String: Bool] = [:]
    var remedy: (label: String, action: () -> Void)?
    var recovery: Recovery = .none
    var excluded: Set<URL> = []
    var learned: [String] = []
    var busy = false
    var live = ""
    var sources: [URL] = []
    var focusID: Int?
    var model: ModelChoice?
    var models: [ModelChoice] = []
    @ObservationIgnored var showSettings: (Pane?) -> Void = { _ in }
    var learn = Prefs.learn {
        didSet { Prefs.learn = learn }
    }
    var crew: [String] = Prefs.crew {
        didSet { Prefs.crew = crew }
    }
    var effort = Prefs.effort {
        didSet { Prefs.effort = effort }
    }
    var brainstormEffort = Prefs.brainstormEffort {
        didSet { Prefs.brainstormEffort = brainstormEffort }
    }
    var prosePolish = Prefs.prosePolish {
        didSet { Prefs.prosePolish = prosePolish }
    }
    var threads: [URL: [BrainstormMessage]] = [:]
    var pinned: [URL] = []
    var proposals: [ProposedFile] = []
    var musing: UUID?
    var activity = ""
    var found: (query: String, hits: [Hit])?
    @ObservationIgnored private var museNote: URL?
    @ObservationIgnored private var seeking: Task<Void, Never>?
    @ObservationIgnored let index = SearchIndex()
    var agentID: String {
        didSet {
            guard agentID != oldValue else { return }
            Prefs.agent = agentID
            swapAgent()
        }
    }

    @ObservationIgnored weak var editor: Page?
    @ObservationIgnored private var saved = ""
    @ObservationIgnored private var deskBase = ""
    @ObservationIgnored private var deskFile: URL?
    @ObservationIgnored private var holding = false
    @ObservationIgnored private var turn = 0
    @ObservationIgnored private var asked: [Int: Asked] = [:]
    @ObservationIgnored private var nudged = 0
    @ObservationIgnored private var decided: [Int: (kept: Int, reverted: Int)] = [:]
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var settle: Task<Void, Never>?
    @ObservationIgnored private var stream: FSEventStreamRef?
    @ObservationIgnored private var agent: Agent
    @ObservationIgnored private var reply = ""
    @ObservationIgnored private var tagged: String?
    @ObservationIgnored private var places: [URL: (NSRange, Int, CGFloat)] = [:]
    @ObservationIgnored private var held: [Tell] = []
    @ObservationIgnored private var proposed = false
    @ObservationIgnored private var briefed: String?
    @ObservationIgnored var mates: [String: Agent] = [:]
    @ObservationIgnored private var matesBriefed: [String: String] = [:]
    @ObservationIgnored private var signed: String?
    @ObservationIgnored private var absent: [String] = []
    @ObservationIgnored private var working: Task<Void, Never>?
    @ObservationIgnored private var runs: [Task<(AgentSpec, String)?, Never>] = []
    @ObservationIgnored private var again: (@MainActor () -> Void)?
    @ObservationIgnored private var forced = false
    @ObservationIgnored private var anchor: String?
    @ObservationIgnored lazy var keeper = makeKeeper()
    @ObservationIgnored let listener = Listener()
    @ObservationIgnored var turnStarted: CFAbsoluteTime = 0
    @ObservationIgnored var firstChangeAt: CFAbsoluteTime?

    init(vault: URL, home: Bool = true, voiceHome: @escaping () -> URL = { URL(fileURLWithPath: Prefs.vault ?? NSHomeDirectory() + "/Quill") }) {
        self.vault = vault
        self.home = home
        self.voiceHome = voiceHome
        desk = Workspace.desks.appending(path: Workspace.key(vault))
        let id = Prefs.agent
        agentID = id
        agent = AgentSpec.named(id).make()
        listener.onPartial = { [weak self] text in
            if case .listening = self?.phase { self?.phase = .listening(text) }
        }
        listener.onLevel = { [weak self] value in self?.level = value }
    }

    var spec: AgentSpec { AgentSpec.named(agentID) }

    var company: [AgentSpec] {
        crew.filter { $0 != agentID }.map(AgentSpec.named).filter { available($0) != false }
    }

    func toggle(mate id: String) {
        if crew.contains(id) {
            crew.removeAll { $0 == id }
            mates.removeValue(forKey: id)?.shutdown()
        } else {
            crew.append(id)
        }
    }

    var recommended: [ModelChoice] {
        var picks = spec.picks.compactMap { id in models.first { $0.id == id } }
        if picks.isEmpty { picks = Array(models.prefix(3)) }
        if let model, !picks.contains(model) { picks = Array(picks.prefix(2)) + [model] }
        return picks
    }

    func available(_ spec: AgentSpec) -> Bool? {
        switch spec.kind {
        case .api: return !Prefs.endpoint.isEmpty
        case .registry(_, _, false): return true
        default:
            let found = spec.binaries.map { installed[$0] }
            if found.contains(true) { return true }
            return found.contains(nil) ? nil : false
        }
    }

    func checkAgents() {
        Task {
            for binary in Set(AgentSpec.all.flatMap(\.binaries)) {
                installed[binary] = await Shell.find(binary) != nil
            }
        }
    }

    func attach(_ editor: Page) {
        self.editor = editor
        editor.titles(notes.map(\.title))
        editor.onPlayed = { [weak self] n in self?.finishedPlaying(n) }
        editor.onReview = { [weak self, weak editor] in
            guard let self, let editor, self.review != editor.review else { return }
            self.review = editor.review
            self.saveSoon()
        }
        editor.onResolve = { [weak self] hunks, outcome in self?.resolved(hunks, outcome) }
        editor.onUndo = { name, back in Ledger.event(back ? "undo" : "redo", detail: name) }
        editor.onOpenNote = { [weak self] link in self?.follow(link) }
        editor.onFiles = { [weak self] in self?.take($0) }
        editor.onEmbed = { [weak self, weak editor] target in
            guard let self, let editor else { return }
            editor.embeds([target: Embeds.payload(target, from: current, root: vault, notes: notes)])
        }
    }

    func replace(_ agent: Agent) {
        self.agent.shutdown()
        self.agent = agent
    }

    func reconnect() {
        guard spec.api else { return }
        swapAgent()
    }

    private func makeKeeper() -> VoiceKeeper {
        let spec = spec
        let keeper = VoiceKeeper(vault: home ? vault : voiceHome()) { spec.make() }
        keeper.onLearned = { [weak self] rules in self?.learned = rules }
        return keeper
    }

    func forgetLearned() {
        keeper.forget()
    }

    private func swapAgent() {
        endTurn()
        let spec = spec
        keeper.make = { spec.make() }
        briefed = nil
        agent.shutdown()
        agent = spec.make()
        models = []
        model = nil
        warm()
    }

    func warm() {
        let agent = agent
        Task {
            try? await agent.prepare(cwd: desk, readable: reachable)
            sync()
        }
        Task { try? await listener.prepare() }
    }

    private func sync() {
        if models != agent.models { models = agent.models }
        if model != agent.model { model = agent.model }
    }

    func choose(model id: String) {
        Prefs.setModel(id, for: agentID)
        let agent = agent
        Task {
            do { try await agent.choose(model: id) } catch { fail(error.localizedDescription) }
            sync()
        }
    }

    func start() {
        Files.roots.insert(vault.standardizedFileURL.path)
        Embeds.warm(vault)
        try? FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: desk, withIntermediateDirectories: true)
        watch()
        warm()
        checkAgents()
        keeper = makeKeeper()
        learned = []
        if home, learn, !FileManager.default.fileExists(atPath: keeper.url.path) || Date.now.timeIntervalSince1970 - Prefs.measuredAt > 86_400 {
            Task { await measure() }
        }
        let last = (home ? Prefs.last : Prefs.last(in: vault.path)).map { URL(fileURLWithPath: $0) }
        refreshLater { [weak self] in
            guard let self, current == nil, let url = notes.first(where: { $0.url.path == last?.path })?.url ?? notes.first?.url else { return }
            open(url)
        }
    }

    func switchVault(_ url: URL) {
        endTurn()
        leave()
        unwatch()
        vault = url
        if home { Prefs.vault = url.path }
        current = nil
        proposals = []
        seeking?.cancel()
        found = nil
        editor?.load("")
        agent.shutdown()
        agent = spec.make()
        start()
    }

    var title: String {
        FileManager.default.displayName(atPath: vault.path)
    }

    var scope: String? {
        guard let current else { return nil }
        let folder = current.deletingLastPathComponent().standardizedFileURL.path
        let root = vault.standardizedFileURL.path
        guard folder == root || folder.hasPrefix(root + "/") else { return nil }
        let rest = folder.dropFirst(root.count).split(separator: "/").map(String.init)
        return ([title] + rest).joined(separator: " › ")
    }

    func refresh() {
        show(Self.scan(vault))
    }

    func refreshLater(then: (@MainActor @Sendable () -> Void)? = nil) {
        if scanning {
            rescan = true
            return
        }
        scanning = true
        let vault = vault
        Task.detached(priority: .userInitiated) {
            let found = Workspace.scan(vault)
            await MainActor.run { [weak self] in
                guard let self else { return }
                scanning = false
                if vault == self.vault { show(found) }
                then?()
                if rescan {
                    rescan = false
                    refreshLater()
                }
            }
        }
    }

    private func show(_ found: [Note]) {
        if found != notes { notes = found }
    }

    nonisolated static func scan(_ vault: URL) -> [Note] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var found: [Note] = []
        let walker = FileManager.default.enumerator(at: vault, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants])
        while let url = walker?.nextObject() as? URL {
            if skipped.contains(url.lastPathComponent) {
                walker?.skipDescendants()
                continue
            }
            guard url.pathExtension.lowercased() == "md" else { continue }
            found.append(Note(url: url, modified: (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast))
        }
        return found.sorted { $0.modified > $1.modified }
    }

    func open(_ url: URL) {
        guard url != current else { return }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            fail("Quill couldn't read \(url.lastPathComponent) as UTF-8 text, so it left the file alone.")
            return
        }
        endTurn()
        leave()
        margin = []
        current = url
        if threads[url] == nil { threads[url] = Threads.load(url) }
        if url.path.hasPrefix(vault.path + "/") {
            if home { Prefs.last = url.path } else { Prefs.setLast(url.path, in: vault.path) }
        } else {
            serve(beside: url)
        }
        saved = text
        let (selection, top, shift) = places[url] ?? (NSRange(location: 0, length: 0), 0, 0)
        var found: [String: [String: Any]] = [:]
        for target in Embeds.targets(in: text) { found[target] = Embeds.payload(target, from: url, root: vault, notes: notes) }
        editor?.embeds(found, early: true)
        editor?.load(text, caret: NSMaxRange(selection) <= (text as NSString).length ? selection.location : 0, top: top, shift: shift)
        if case .failed = phase { phase = .idle }
    }

    private func serve(beside note: URL) {
        let folder = note.deletingLastPathComponent().standardizedFileURL
        let broad = folder.path == "/" || folder.path == URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.path
        Files.roots.insert(broad ? folder.appending(path: "assets").path : folder.path)
    }

    private func leave() {
        editor?.land()
        settleReview()
        flushSave()
        guard let url = current, let editor else { return }
        places[url] = (editor.selectedRange(), editor.top, editor.shift)
        let name = url.deletingPathExtension().lastPathComponent
        guard name.wholeMatch(of: /Untitled( \d+)?/) != nil,
              let first = editor.text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first,
              first.hasPrefix("# ")
        else { return }
        let heading = first.dropFirst(2)
            .replacingOccurrences(of: ":", with: "-")
            .filter { !"*_`#[]".contains($0) }
            .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ".")))
        guard !heading.isEmpty else { return }
        rename(Note(url: url, modified: .now), to: String(heading.prefix(80)))
        if let renamed = current, renamed != url { places[renamed] = places.removeValue(forKey: url) }
    }

    private func settleReview() {
        guard let editor, !editor.review.isEmpty else { return }
        let hunks = editor.review.hunks
        editor.setReview(Review())
        resolved(hunks, .unreviewed)
    }

    func create(in folder: URL? = nil) {
        let folder = folder ?? vault
        var name = "Untitled"
        var n = 2
        while FileManager.default.fileExists(atPath: folder.appending(path: "\(name).md").path) {
            name = "Untitled \(n)"
            n += 1
        }
        let url = folder.appending(path: "\(name).md")
        try? "# \n".write(to: url, atomically: true, encoding: .utf8)
        forgetThread(url)
        notes.insert(Note(url: url, modified: .now), at: 0)
        open(url)
        editor?.setSelectedRange(NSRange(location: 2, length: 0))
        editor?.focus()
    }

    func mentions(_ token: Substring) -> [Mention] {
        let home = NSHomeDirectory()
        func mention(_ url: URL, folder: Bool) -> Mention {
            let path = url.path.hasPrefix(home + "/") ? String(url.path.dropFirst(home.count + 1)) : url.path
            return Mention(url: url, insert: path + (folder ? "/" : " "), folder: folder)
        }
        if let slash = token.lastIndex(of: "/") {
            let dir = located(String(token[..<slash]))
            let prefix = token[token.index(after: slash)...].lowercased()
            let keys: [URLResourceKey] = [.isDirectoryKey]
            let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
            return items
                .filter { prefix.isEmpty || $0.lastPathComponent.lowercased().hasPrefix(prefix) }
                .filter { browsable($0.path) }
                .map { mention($0, folder: (try? $0.resourceValues(forKeys: Set(keys)).isDirectory) == true) }
                .sorted { $0.folder != $1.folder ? $0.folder : $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
                .prefix(7).map { $0 }
        }
        let q = token.lowercased()
        let titled = notes.filter { q.isEmpty || $0.title.lowercased().contains(q) }
            .sorted { a, b in
                let pa = a.title.lowercased().hasPrefix(q), pb = b.title.lowercased().hasPrefix(q)
                return pa != pb ? pa : a.modified > b.modified
            }
            .prefix(q.isEmpty ? 5 : 4)
            .map { mention($0.url, folder: false) }
        guard !q.isEmpty else { return Array(titled) }
        let folders = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: home), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [])
            .filter { $0.hasDirectoryPath && $0.lastPathComponent.lowercased().hasPrefix(q) && browsable($0.path) }
            .prefix(3)
            .map { mention($0, folder: true) }
        return Array(titled) + folders
    }

    func cite(_ path: String) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let skip = [deskFile, keeper.url, Guide.skill].compactMap { $0?.standardizedFileURL.path }
        guard !skip.contains(where: { url.path == $0 || url.path.hasPrefix($0 + "/") }), !sources.contains(url) else { return }
        sources.append(url)
    }

    func reveal(_ url: URL) {
        if url.pathExtension.lowercased() == "md", url.path.hasPrefix(vault.path + "/") { return open(url) }
        var folder: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &folder)
        if folder.boolValue { NSWorkspace.shared.activateFileViewerSelecting([url]) } else { NSWorkspace.shared.open(url) }
    }

    func follow(_ link: String) {
        let name = link.components(separatedBy: "#")[0].trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let path = name.lowercased().hasSuffix(".md") ? String(name.dropLast(3)) : name
        if let note = notes.first(where: { $0.title.caseInsensitiveCompare(path) == .orderedSame })
            ?? notes.first(where: { $0.url.path.lowercased().hasSuffix("/" + path.lowercased() + ".md") }) {
            return open(note.url)
        }
        let url = vault.appending(path: path.replacingOccurrences(of: ":", with: "-") + ".md").standardizedFileURL
        guard url.path.hasPrefix(vault.standardizedFileURL.path + "/") else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "# \(url.deletingPathExtension().lastPathComponent)\n\n".write(to: url, atomically: true, encoding: .utf8)
        forgetThread(url)
        notes.insert(Note(url: url, modified: .now), at: 0)
        open(url)
    }

    @discardableResult
    func rename(_ note: Note, to title: String) -> String? {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, clean != note.title else { return nil }
        if note.url == current { endTurn() }
        let target = note.url.deletingLastPathComponent().appending(path: "\(clean).md")
        guard !FileManager.default.fileExists(atPath: target.path) else { return "There's already a note named “\(clean)”." }
        flushSave()
        do {
            try FileManager.default.moveItem(at: note.url, to: target)
            moveThread(from: note.url, to: target)
            if current == note.url {
                current = target
                if home { Prefs.last = target.path } else { Prefs.setLast(target.path, in: vault.path) }
                transcript[target] = transcript.removeValue(forKey: note.url)
            }
            notes = notes.map { $0.url == note.url ? Note(url: target, modified: $0.modified) : $0 }
            return nil
        } catch {
            return "Couldn't rename “\(note.title)”."
        }
    }

    func trash(_ note: Note) {
        if current == note.url {
            endTurn()
            current = nil
            editor?.load("")
        }
        try? FileManager.default.trashItem(at: note.url, resultingItemURL: nil)
        notes.removeAll { $0.url == note.url }
        if current == nil, let first = notes.first { open(first.url) }
    }

    func edited() {
        if !margin.isEmpty, let editor {
            let doc = editor.buffer
            let moved = margin.compactMap { note -> MarginNote? in
                var note = note
                note.range = doc.range(of: note.quote, options: [.caseInsensitive, .diacriticInsensitive])
                return note.range.location == NSNotFound ? nil : note
            }
            if moved != margin { margin = moved }
        }
        saveSoon()
    }

    private func saveSoon() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    func flushSave() {
        saveTask?.cancel()
        save()
    }

    private func save() {
        saveTask = nil
        guard let url = current, let editor else { return }
        let text = editor.review.accepted(editor.text)
        guard text != saved else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            saved = text
        } catch {
            fail("Couldn't save \(url.lastPathComponent).")
        }
    }

    private func whenIdle(_ then: @escaping () -> Void) -> Bool {
        guard editor?.isPlaying == true else { return false }
        guard settle == nil else { return true }
        settle = Task { [weak self] in
            while self?.editor?.isPlaying == true, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(60)) }
            guard !Task.isCancelled else { return }
            self?.settle = nil
            then()
        }
        return true
    }

    func reconcileVault() {
        guard let url = current, let editor else { return }
        guard let disk = try? String(contentsOf: url, encoding: .utf8), disk != saved else { return }
        if whenIdle({ [weak self] in self?.reconcileVault() }) { return }
        let changes = merge(base: saved, current: editor.text, proposed: disk)
        saved = disk
        editor.play(changes, as: .other, turn: 0)
    }

    func refreshEmbeds(_ changed: [String]) {
        guard let editor, let current else { return }
        let others = changed.map { URL(fileURLWithPath: $0) }.filter { $0.standardizedFileURL != current.standardizedFileURL && !$0.lastPathComponent.hasPrefix(".") }
        guard !others.isEmpty else { return }
        let names = Set(others.map { $0.deletingPathExtension().lastPathComponent.lowercased() })
        var found: [String: [String: Any]] = [:]
        for target in Embeds.targets(in: editor.text) {
            let file = (target.hasPrefix("path:") ? String(target.dropFirst(5)) : target).split(separator: "#").first.map(String.init) ?? target
            guard names.contains(URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent.lowercased()) else { continue }
            found[target] = Embeds.payload(target, from: current, root: vault, notes: notes)
        }
        editor.embeds(found)
    }

    func reconcileDesk() {
        guard busy, !forced, let file = deskFile, let editor else { return }
        guard let disk = try? String(contentsOf: file, encoding: .utf8), disk != deskBase else { return }
        if whenIdle({ [weak self] in self?.reconcileDesk() }) { return }
        let (old, new) = changedParagraphs(base: deskBase, proposed: disk)
        let bad = introducedTells(before: old, after: new, allowing: Prefs.ownTells)
        if !bad.isEmpty, holding {
            held += bad
            try? deskBase.write(to: file, atomically: true, encoding: .utf8)
            Ledger.event("held", detail: bad.map { "\($0.kind): \($0.phrase)" }.joined(separator: "; "))
            return
        }
        let flags = bad.map { "\($0.kind): “\($0.phrase.trimmingCharacters(in: .whitespaces))”" }
        let changes = merge(base: deskBase, current: editor.text, proposed: disk)
        deskBase = disk
        proposed = true
        guard !changes.isEmpty else { return }
        if firstChangeAt == nil { firstChangeAt = CFAbsoluteTimeGetCurrent() }
        phase = .applying(editor.review.turn(turn).count + changes.count)
        if let first = changes.first { editor.present(editor.paragraph(at: first.range.location)) }
        editor.play(changes, as: .agent(turn: turn, flags: flags, by: signed), turn: turn)
    }

    var reachable: [URL] { [vault] + voiceSources.filter { $0 != vault } + (Guide.skill.map { [$0] } ?? []) + pinned.filter { !browsable($0.path) } }

    var voiceSources: [URL] {
        let base = home ? vault : voiceHome()
        return [base] + Prefs.voiceSources.map { URL(fileURLWithPath: $0) }.filter { $0 != base }
    }

    nonisolated static func key(_ note: URL) -> String {
        var h: UInt64 = 1469598103934665603
        for b in note.standardizedFileURL.path.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 36)
    }

    @discardableResult
    func measure() async -> Fingerprint {
        let f = await keeper.measure(voiceSources)
        refreshLater()
        return f
    }

    func reads(for draft: String) -> Reads {
        guard let editor else { return Reads(place: .note, links: []) }
        let doc = editor.buffer
        let sel = editor.selectedRange()
        let around = sel.length > 0 ? sel : paragraph(around: NSRange(location: min(sel.location, doc.length), length: 0), in: doc)
        let passage = around.length > 0 ? doc.substring(with: around) : ""
        let bare = passage.trimmingCharacters(in: .whitespacesAndNewlines)
        let place: Reads.Place = sel.length > 0 ? .selection(sel) : bare.isEmpty || bare.hasPrefix("#") ? .note : .paragraph(around)
        return Reads(place: place, links: Links.found(in: [draft, passage]))
    }

    var action: String? {
        if let remedy { return remedy.label }
        switch recovery {
        case .none: return nil
        case .retry: return "Try again"
        case .another: return fallback.map { "Ask \($0.name)" }
        case .signIn: return "Sign in"
        case .settings: return "Open Settings"
        }
    }

    func act() {
        guard let remedy else { return recover() }
        remedy.action()
        phase = .idle
    }

    var lastReply: Line? {
        current.flatMap { transcript[$0]?.last { !$0.failed } }
    }

    func reopen() {
        guard let line = lastReply else { return }
        answer(line.reply, at: line.quote)
    }

    private func answer(_ text: String, at quote: String?) {
        guard !fitsPill(text), let quote, let editor, case let found = editor.buffer.range(of: quote), found.location != NSNotFound else {
            phase = .said(text)
            return
        }
        margin.removeAll(where: \.reply)
        margin.append(MarginNote(id: -1, range: found, quote: quote, note: text, reply: true))
        phase = .said("Answered in the margin.")
    }

    func exclude(_ link: URL) {
        excluded.insert(link)
    }

    var fallback: AgentSpec? {
        AgentSpec.all.first { $0.id != agentID && !$0.api && available($0) == true }
    }

    func recover() {
        switch recovery {
        case .none: return
        case .retry:
            again?()
        case .another:
            guard let again, let fallback else { return }
            agentID = fallback.id
            again()
        case .signIn, .settings:
            phase = .idle
            showSettings(.cowriters)
        }
    }

    func finishedPlaying(_ count: Int) {
        if !busy, case .applying = phase { phase = .done(review.hunks.count) }
    }

    func ask(_ words: String, notesOnly forcing: Bool = false) {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, current != nil, editor != nil, !busy else {
            if words.isEmpty { phase = .idle }
            return
        }
        edit(words, notesOnly: forcing || QuillCore.notesOnly(words), idea: nil)
    }

    func applyBrainstorm(_ idea: String) {
        let idea = idea.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idea.isEmpty else { return }
        edit("Apply this to the note.", notesOnly: false, idea: idea)
    }

    private func ready(then retry: @escaping @MainActor () -> Void) -> (url: URL, editor: Page)? {
        guard let url = current, let editor, !busy else { return nil }
        if available(spec) == false {
            let spec = spec
            Task { [weak self] in
                guard let self else { return }
                for binary in spec.binaries { installed[binary] = await Shell.find(binary) != nil }
                if available(spec) == false {
                    fail("\(spec.name) needs \(spec.need). Install it, or choose another co-writer.", recovery: .settings)
                } else {
                    retry()
                }
            }
            return nil
        }
        if editor.isPlaying {
            Task {
                await editor.settled()
                retry()
            }
            return nil
        }
        return (url, editor)
    }

    private func workingCopy(of url: URL, text: String) -> (id: Int, room: URL, file: URL)? {
        let title = url.deletingPathExtension().lastPathComponent
        let fm = FileManager.default
        for stale in (try? fm.contentsOfDirectory(at: desk, includingPropertiesForKeys: nil)) ?? [] { try? fm.removeItem(at: stale) }
        turn += 1
        let room = desk.appending(path: "\(Self.key(url))-\(turn)")
        try? fm.createDirectory(at: room, withIntermediateDirectories: true)
        let file = room.appending(path: "\(title).md")
        do { try text.write(to: file, atomically: true, encoding: .utf8) } catch {
            fail("Couldn't prepare a working copy of \(title).")
            return nil
        }
        return (turn, room, file)
    }

    private func begin(_ id: Int, url: URL, file: URL, text: String, request: String, links: [URL], notesOnly only: Bool, polish: Bool) {
        deskFile = file
        deskBase = text
        forced = only
        signed = nil
        absent = []
        busy = true
        asked[id] = Asked(note: url.lastPathComponent, request: request, agent: agentID)
        held = []
        holding = polish
        proposed = false
        tagged = nil
        reply = ""
        live = ""
        sources = links
        turnStarted = CFAbsoluteTimeGetCurrent()
        firstChangeAt = nil
        nudged = editor?.nudges ?? 0
    }

    private func fetch(_ links: [URL]) async -> [Request.Source] {
        let pages = await Links.read(links)
        return links.map { url in Request.Source(url: url.absoluteString, text: pages.first { $0.url == url }?.text ?? "") }
    }

    private func receive(_ event: AgentEvent, file: URL, note: URL) {
        switch event {
        case .activity, .text:
            break
        case .focus(let passage):
            focus(passage)
        case .proposed(let next):
            try? next.write(to: file, atomically: true, encoding: .utf8)
            reconcileDesk()
        case .notes(let json):
            tagged = json
        case .read(let path):
            cite(path)
        case .proposedFile(let path, let content):
            propose(path, content, beside: note)
        }
    }

    private func edit(_ words: String, notesOnly only: Bool, idea: String?) {
        let retry: @MainActor () -> Void = { [weak self] in
            if let idea { self?.applyBrainstorm(idea) } else { self?.ask(words, notesOnly: only) }
        }
        guard !busy, current != nil else { return }
        again = retry
        guard let (url, editor) = ready(then: retry) else { return }
        flushSave()
        let text = editor.text
        let title = url.deletingPathExtension().lastPathComponent
        guard let (id, room, file) = workingCopy(of: url, text: text) else { return }
        let sel = editor.selectedRange()
        let doc = text as NSString
        let selection = sel.length > 0 ? doc.substring(with: sel) : nil
        let crewing = only || idea != nil ? [] : company
        let scope = reads(for: idea == nil ? words : "")
        let links = idea == nil ? scope.links.filter { !excluded.contains($0) } : []
        excluded = []
        let passage = scope.range ?? NSRange(location: 0, length: doc.length)
        let paragraph: String? = if idea == nil, case .paragraph(let r) = scope.place { doc.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines) } else { nil }
        var request = Request(words: words, title: title, path: file.path, text: text, selection: selection, paragraph: paragraph, notesOnly: only,
                              peers: crewing.map(\.name), folder: url.deletingLastPathComponent().path, root: vault.path,
                              pinned: pinned.map(\.path), allowNewFiles: true)
        let said = idea == nil ? words : "Apply the brainstorm to the note"
        begin(id, url: url, file: file, text: text, request: said, links: links, notesOnly: only, polish: prosePolish)
        margin = []
        anchor = doc.substring(with: passage).split(separator: "\n").lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }.map { String($0.prefix(80)) }
        signed = crewing.isEmpty ? nil : spec.name
        let voice = keeper.notes
        if idea == nil, let r = scope.range { editor.present(editor.paragraph(at: r.location)) } else { editor.sweep() }
        phase = .thinking(idea != nil ? "Reading the idea" : sel.length > 0 ? "Reading the selection" : paragraph != nil ? "Reading the paragraph" : "Reading the note", words: said)
        let agent = agent
        let effort = effort
        working = Task { [weak self] in
            guard let self else { return }
            var failure: Error?
            do {
                Registry.status = { [weak self] note in
                    guard let self, case .thinking(_, let w) = phase else { return }
                    phase = .thinking(note, words: w)
                }
                if !links.isEmpty {
                    phase = .thinking(links.count == 1 ? "Reading the link" : "Reading \(links.count) links", words: said)
                    request.sources = await fetch(links)
                    guard turn == id else { return }
                }
                let lead = spec.name
                let runs = crewing.map { mate in
                    Task { await self.run(mate, request, id: id, title: title, voice: voice, effort: effort, peers: [lead] + crewing.filter { $0 != mate }.map(\.name)) }
                }
                self.runs = runs
                try await agent.prepare(cwd: desk, readable: reachable)
                sync()
                guard turn == id else { return }
                let brief = agent.conversation == nil || agent.conversation != briefed
                let briefing = brief ? Guide.briefing() : nil
                var body = if let idea {
                    (briefing.map { "\($0)\n\n---\n\n" } ?? "") + applyBrainstormPrompt(idea: idea, request: request, canEditFiles: agent.canEditFiles, voice: voice)
                } else {
                    prompt(request, canEditFiles: agent.canEditFiles, voice: voice, briefing: briefing)
                }
                for attempt in 0..<2 {
                    try await agent.send(body, file: file, base: deskBase, links: links, effort: effort, allowNewFiles: true) { event in
                        guard self.turn == id else { return }
                        switch event {
                        case .activity(let a):
                            if case .thinking(_, let w) = self.phase { self.phase = .thinking(a, words: w) }
                        case .text(let t):
                            self.reply += t
                            self.live = readable(self.reply)
                        default:
                            self.receive(event, file: file, note: url)
                        }
                    }
                    guard turn == id else { return }
                    briefed = agent.conversation
                    try? await Task.sleep(for: .milliseconds(150))
                    reconcileDesk()
                    guard !held.isEmpty, attempt == 0 else { break }
                    asked[id]?.held = held.map(\.phrase)
                    asked[id]?.retried = true
                    holding = false
                    let phrases = Array(Set(held.map { "“\($0.phrase.trimmingCharacters(in: .whitespaces))”" })).prefix(2).joined(separator: " and ")
                    phase = .thinking("Rewriting without \(phrases)", words: said)
                    reply = ""
                    body = retryPrompt(held, canEditFiles: agent.canEditFiles)
                    held = []
                }
                if !runs.isEmpty {
                    phase = .thinking("Waiting for \(crewing.map(\.name).joined(separator: " and "))", words: said)
                    var versions: [(AgentSpec, String)] = []
                    for run in runs { if let v = await run.value { versions.append(v) } }
                    guard turn == id else { return }
                    await stackCrew(versions, original: text)
                }
            } catch {
                failure = error
            }
            guard turn == id else { return }
            await settleTurn(id: id, url: url, room: room, file: file, failure: failure, words: said)
        }
    }

    func brainstorm(_ words: String) {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !busy, current != nil else { return }
        let note = current
        again = { [weak self] in
            guard let self, current == note else { return }
            dropFailedExchange()
            brainstorm(words)
        }
        guard let (url, editor) = ready(then: { [weak self] in self?.brainstorm(words) }) else { return }
        flushSave()
        let text = editor.text
        let title = url.deletingPathExtension().lastPathComponent
        guard let (id, room, file) = workingCopy(of: url, text: text) else { return }
        let sel = editor.selectedRange()
        let selection = sel.length > 0 ? (text as NSString).substring(with: sel) : nil
        let only = QuillCore.notesOnly(words)
        let links = reads(for: words).links.filter { !excluded.contains($0) }
        excluded = []
        var request = Request(words: words, title: title, path: file.path, text: text, selection: selection, notesOnly: only,
                              folder: url.deletingLastPathComponent().path, root: vault.path,
                              brainstorm: true, history: history(for: url), pinned: pinned.map(\.path), allowNewFiles: true)
        begin(id, url: url, file: file, text: text, request: words, links: links, notesOnly: only, polish: false)
        anchor = nil
        let voice = keeper.notes
        let answer = BrainstormMessage(role: .assistant, text: "")
        threads[url, default: []] += [BrainstormMessage(role: .writer, text: words), answer]
        persistThread(url)
        museNote = url
        musing = answer.id
        activity = "Thinking"
        phase = .idle
        let agent = agent
        let effort = brainstormEffort
        working = Task { [weak self] in
            guard let self else { return }
            var failure: Error?
            do {
                Registry.status = { [weak self] note in
                    guard let self, musing != nil else { return }
                    activity = note
                }
                if !links.isEmpty {
                    activity = links.count == 1 ? "Reading the link" : "Reading \(links.count) links"
                    request.sources = await fetch(links)
                    guard turn == id else { return }
                }
                try await agent.prepare(cwd: desk, readable: reachable)
                sync()
                guard turn == id else { return }
                let brief = agent.conversation == nil || agent.conversation != briefed
                let body = prompt(request, canEditFiles: agent.canEditFiles, voice: voice, briefing: brief ? Guide.briefing() : nil)
                try await agent.send(body, file: file, base: deskBase, links: links, effort: effort, allowNewFiles: true) { event in
                    guard self.turn == id else { return }
                    switch event {
                    case .activity(let a):
                        self.activity = a
                    case .text(let t):
                        self.reply += t
                        let shown = withoutNotes(self.reply)
                        self.activity = "Writing"
                        self.revise(answer.id, in: url) { $0.text = shown }
                    default:
                        self.receive(event, file: file, note: url)
                    }
                }
                guard turn == id else { return }
                briefed = agent.conversation
                try? await Task.sleep(for: .milliseconds(150))
            } catch {
                failure = error
            }
            guard turn == id else { return }
            await settleBrainstorm(id: id, url: url, answer: answer.id, room: room, file: file, failure: failure, words: words)
        }
    }

    private func dropFailedExchange() {
        guard let current, threads[current]?.last?.failure != nil else { return }
        threads[current]?.removeLast()
        if threads[current]?.last?.role == .writer { threads[current]?.removeLast() }
        persistThread(current)
    }

    private func finish(id: Int, url: URL, room: URL, file: URL, words: String) async -> Int {
        reconcileDesk()
        while editor?.isPlaying == true || settle != nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard turn == id else { return 0 }
        let before = Set(proposals.map(\.id))
        collect(from: room, working: file, note: url)
        busy = false
        deskFile = nil
        working = nil
        runs = []
        editor?.present(nil)
        flushSave()
        let latency = firstChangeAt.map { $0 - turnStarted }
        Log.turn(words: words, agent: agentID, total: CFAbsoluteTimeGetCurrent() - turnStarted, firstChange: latency)
        return proposals.filter { !before.contains($0.id) }.count
    }

    private func recovery(for failure: Error) -> Recovery {
        let cause = (failure as? AgentError)?.recovery ?? .retry
        return cause == .another && fallback == nil ? .retry : cause
    }

    private func marginNotes(in raw: String) -> String? {
        guard forced || raw.contains("<notes>") || tagged != nil, let editor,
              let found = QuillCore.notes(from: tagged.map { "<notes>\($0)</notes>" } ?? raw, in: editor.text), !found.isEmpty else { return nil }
        margin = found
        return found.count == 1 ? "One note in the margin." : "\(found.count) notes in the margin."
    }

    private func settleBrainstorm(id: Int, url: URL, answer: UUID, room: URL, file: URL, failure: Error?, words: String) async {
        let files = await finish(id: id, url: url, room: room, file: file, words: words)
        guard turn == id else { return }
        defer { close(id) }
        let raw = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = withoutNotes(raw)
        let pending = editor?.review.turn(id).count ?? 0
        let noted = failure == nil ? marginNotes(in: raw) : nil
        let fallbackText = noted ?? (pending > 0 ? "I changed the note. Keep or revert the edits there." : files > 0 ? "I proposed \(files == 1 ? "a new file" : "\(files) new files")." : "No reply.")
        let read = sources
        sources = []
        musing = nil
        museNote = nil
        activity = ""
        revise(answer, in: url) {
            $0.text = failure == nil && shown.isEmpty ? fallbackText : shown
            $0.sources = read
            $0.failure = failure?.localizedDescription
        }
        persistThread(url)
        if let failure {
            phase = .failed(failure.localizedDescription)
            recovery = recovery(for: failure)
        } else if pending > 0 {
            if editor?.nudges == nudged { editor?.focusFirst() }
            phase = .done(pending)
        } else {
            phase = .idle
        }
    }

    private func run(_ mate: AgentSpec, _ request: Request, id: Int, title: String, voice: String?, effort: Effort, peers: [String]) async -> (AgentSpec, String)? {
        let fm = FileManager.default
        let dir = desk.appending(path: "crew-\(id)/\(mate.id)")
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "\(title).md")
        guard (try? request.text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return nil }
        let agent = mates[mate.id] ?? mate.make()
        mates[mate.id] = agent
        var asked = request
        asked.path = file.path
        asked.peers = peers
        asked.allowNewFiles = false
        var version = request.text
        do {
            try await agent.prepare(cwd: dir, readable: reachable)
            guard turn == id else { return nil }
            let brief = agent.conversation == nil || agent.conversation != matesBriefed[mate.id]
            let body = prompt(asked, canEditFiles: agent.canEditFiles, voice: voice, briefing: brief ? Guide.briefing() : nil)
            try await agent.send(body, file: file, base: request.text, links: request.sources.compactMap { URL(string: $0.url) }, effort: effort, allowNewFiles: false) { event in
                if case .proposed(let next) = event { version = next }
            }
            matesBriefed[mate.id] = agent.conversation
        } catch {
            guard turn == id else { return nil }
            Ledger.event("crew-failed", detail: "\(mate.id): \(error.localizedDescription)")
            let why = error.localizedDescription.split(separator: ".").first.map { "\($0)." } ?? "it stopped."
            absent.append("\(mate.name) couldn't answer: \(why)")
            return nil
        }
        if agent.canEditFiles, let disk = try? String(contentsOf: file, encoding: .utf8) { version = disk }
        return version == request.text ? nil : (mate, version)
    }

    private func stackCrew(_ versions: [(AgentSpec, String)], original: String) async {
        reconcileDesk()
        while editor?.isPlaying == true || settle != nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard let editor, !versions.isEmpty else { return }
        let (combined, forks) = stack(base: original, versions: [deskBase] + versions.map(\.1))
        let changes = merge(base: deskBase, current: editor.text, proposed: combined)
        deskBase = combined
        if let deskFile { try? combined.write(to: deskFile, atomically: true, encoding: .utf8) }
        if !changes.isEmpty {
            proposed = true
            if firstChangeAt == nil { firstChangeAt = CFAbsoluteTimeGetCurrent() }
        }
        let authors = changes.map { change -> String in
            let added = change.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return versions.first { !added.isEmpty && $0.1.contains(added) }?.0.name ?? versions[0].0.name
        }
        var placed: [Change] = []
        for name in versions.map(\.0.name) {
            let mine = zip(changes, authors).filter { $0.1 == name }.map(\.0)
            guard !mine.isEmpty else { continue }
            let moved = mine.map { c -> Change in
                let shift = placed.filter { $0.range.location < c.range.location }.reduce(0) { $0 + $1.text.utf16.count - $1.range.length }
                return Change(range: NSRange(location: c.range.location + shift, length: c.range.length), text: c.text)
            }
            phase = .applying(editor.review.turn(turn).count + moved.count)
            editor.play(moved, as: .agent(turn: turn, flags: [], by: name), turn: turn)
            while editor.isPlaying { try? await Task.sleep(for: .milliseconds(50)) }
            placed += mine
        }
        guard editor.text == combined else { return }
        editor.offer(spans(forks, in: combined, names: [spec.name] + versions.map(\.0.name)))
    }

    private func settleTurn(id: Int, url: URL, room: URL, file: URL, failure: Error?, words: String) async {
        let files = await finish(id: id, url: url, room: room, file: file, words: words)
        guard turn == id else { return }
        defer { close(id) }
        if let failure {
            let message = failure.localizedDescription
            transcript[url, default: []].append(Line(words: words, reply: message, failed: true))
            phase = .failed(message)
            recovery = recovery(for: failure)
            return
        }
        let raw = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let pending = editor?.review.turn(id).count ?? 0
        if pending > 0, editor?.nudges == nudged { editor?.focusFirst() }
        let said = crisp(readable(raw), sentences: pending > 0 ? 1 : 3)
        if let summary = marginNotes(in: raw) {
            transcript[url, default: []].append(Line(words: words, reply: summary))
            phase = .said(summary)
            return
        }
        if asked[id]?.retried == true, !proposed {
            let summary = said.isEmpty ? "I couldn't make that edit without breaking your rules. Try asking another way." : said
            transcript[url, default: []].append(Line(words: words, reply: summary, quote: anchor))
            answer(summary, at: anchor)
            return
        }
        let counted = pending > 0 ? (pending == 1 ? "1 change." : "\(pending) changes.") : files > 0 ? (files == 1 ? "1 new file to review." : "\(files) new files to review.") : "Nothing to change."
        let summary = said.isEmpty ? counted : said
        let full = ([absent.isEmpty ? said : summary] + absent).filter { !$0.isEmpty }.joined(separator: " ")
        transcript[url, default: []].append(Line(words: words, reply: absent.isEmpty ? summary : full, quote: anchor))
        if full.isEmpty { phase = pending == 0 && files > 0 ? .said(summary) : .done(pending) } else { answer(full, at: anchor) }
    }

    private func focus(_ passage: String) {
        guard let editor else { return }
        let doc = editor.buffer as NSString
        var r = doc.range(of: passage)
        if r.location == NSNotFound, let line = passage.split(separator: "\n").first(where: { $0.count > 12 }) { r = doc.range(of: String(line)) }
        guard r.location != NSNotFound else { return }
        editor.present(editor.paragraph(at: r.location))
        if case .thinking(_, let w) = phase { phase = .thinking("Editing here", words: w) }
    }

    private func retryPrompt(_ tells: [Tell], canEditFiles: Bool) -> String {
        let list = tells.map { "- \($0.kind): “\($0.phrase)”" }.joined(separator: "\n")
        return """
        Quill did not apply your last edit. It introduced patterns the writer's editorial rules forbid:
        \(list)
        The working copy is back to how it was before that edit. Make the edit again without these patterns, \(canEditFiles ? "editing the file directly" : "calling the edit tool"). Keep everything else the same. Then reply as before.
        """
    }

    private func resolved(_ hunks: [Hunk], _ outcome: Outcome) {
        guard let editor, !hunks.isEmpty else { return }
        let doc = NSString(string: editor.text)
        for h in hunks {
            guard asked[h.turn] != nil, NSMaxRange(h.range) <= doc.length else { continue }
            var e = exchange(h, request: asked[h.turn]?.request ?? "", outcome: outcome, in: doc, at: h.range)
            if outcome == .reverted || outcome == .undone { e.final = e.before }
            e.by = h.by
            if h.versions.count > 1 {
                e.offered = h.versions.map(\.by)
                if outcome == .kept { Ledger.event("version-kept", detail: "\(h.by ?? "-") of \(h.versions.map(\.by).joined(separator: ", "))") }
            }
            asked[h.turn]?.exchanges.append(e)
        }
        Ledger.event(outcome.rawValue, detail: "\(hunks.count)")
        for t in Set(hunks.map(\.turn)) where !(busy && t == turn) {
            let left = editor.review.turn(t).filter { h in !hunks.contains { $0.id == h.id } }
            if left.isEmpty { close(t, force: true) }
        }
    }

    private func close(_ id: Int, force: Bool = false) {
        guard let a = asked[id], force || editor?.review.turn(id).isEmpty ?? true else { return }
        asked[id] = nil
        guard !a.exchanges.isEmpty || !a.held.isEmpty || a.retried else { return }
        Ledger.append(TurnRecord(id: a.id, at: .now, note: a.note, request: a.request,
                                 agent: a.agent, held: a.held, retried: a.retried, exchanges: a.exchanges), to: Ledger.turns)
        if !a.exchanges.isEmpty, learn { keeper.distillIfDue() }
    }

    func keep(_ hunks: [Hunk]? = nil) {
        guard let editor else { return }
        if editor.isPlaying {
            Task { [weak self] in
                await editor.settled()
                self?.keep(hunks)
            }
            return
        }
        let list = (hunks ?? editor.review.hunks).filter { editor.review.hunk($0.id) != nil }
        editor.keep(list)
        decide(list, kept: true)
    }

    func revert(_ hunks: [Hunk]? = nil) {
        guard let editor else { return }
        if editor.isPlaying {
            Task { [weak self] in
                await editor.settled()
                self?.revert(hunks)
            }
            return
        }
        let list = (hunks ?? editor.review.hunks).filter { editor.review.hunk($0.id) != nil }
        editor.revert(list)
        decide(list, kept: false)
    }

    private func decide(_ list: [Hunk], kept: Bool) {
        guard let editor else { return }
        for h in list {
            if kept { decided[h.turn, default: (0, 0)].kept += 1 } else { decided[h.turn, default: (0, 0)].reverted += 1 }
        }
        for t in Set(list.map(\.turn)) where editor.review.turn(t).isEmpty && !(busy && t == turn) {
            guard let c = decided.removeValue(forKey: t) else { continue }
            phase = .decided([c.kept > 0 ? "\(c.kept) kept" : nil, c.reverted > 0 ? "\(c.reverted) reverted" : nil].compactMap { $0 }.joined(separator: ", "))
        }
        if editor.review.isEmpty, case .done = phase { phase = .idle }
    }

    var focused: Hunk? {
        guard let editor else { return nil }
        let sel = editor.selectedRange()
        return editor.review.hunks.first { NSIntersectionRange($0.range, sel).length > 0 || NSLocationInRange(sel.location, $0.range) || sel.location == NSMaxRange($0.range) }
    }

    @discardableResult
    func flip(_ forward: Bool) -> Bool {
        guard let editor, let h = focused, h.versions.count > 1, editor.selectedRange().length == 0 else { return false }
        let n = h.versions.count
        editor.flip(h.id, to: (h.shown + (forward ? 1 : n - 1)) % n)
        return true
    }

    func step(_ forward: Bool) {
        guard let editor, !editor.review.isEmpty else { return }
        let at = editor.selectedRange().location
        let hunks = editor.review.hunks
        let next = forward
            ? hunks.first { $0.range.location > at } ?? hunks.first
            : hunks.last { NSMaxRange($0.range) < at } ?? hunks.last
        guard let next else { return }
        editor.setSelectedRange(NSRange(location: next.range.location, length: 0))
        editor.reveal(next.range)
    }

    func fail(_ message: String, remedy: (String, () -> Void)? = nil, recovery: Recovery = .none) {
        phase = .failed(message)
        self.remedy = remedy.map { (label: $0.0, action: $0.1) }
        self.recovery = recovery
    }

    func cancelTurn() {
        if listener.isListening { listener.cancel() }
        if busy { endTurn() } else { phase = .idle }
    }

    func endTurn() {
        guard busy else { return }
        working?.cancel()
        working = nil
        runs.forEach { $0.cancel() }
        runs = []
        agent.cancel()
        mates.values.forEach { $0.cancel() }
        let id = turn
        turn += 1
        settle?.cancel()
        settle = nil
        editor?.land()
        stopMusing()
        busy = false
        deskFile = nil
        editor?.present(nil)
        phase = .idle
        close(id)
        flushSave()
    }

    private func stopMusing() {
        guard let musing, let museNote else { return }
        if threads[museNote]?.first(where: { $0.id == musing })?.text.isEmpty == true {
            threads[museNote]?.removeAll { $0.id == musing }
        }
        persistThread(museNote)
        self.musing = nil
        self.museNote = nil
        activity = ""
    }

    func quit() {
        endTurn()
        leave()
        unwatch()
        agent.shutdown()
    }

    func take(_ files: [Dropped]) {
        guard let note = current, let editor else { return }
        let folder = note.deletingLastPathComponent()
        var inserts: [String] = []
        var refused: [String] = []
        for file in files {
            if let data = file.data {
                if let saved = saveImage(data, named: file.name, mime: file.mime, in: folder) { inserts.append("![](assets/\(saved))") } else { refused.append(file.name) }
            } else if let text = file.text {
                if let insert = place(text, named: file.name, beside: note) { inserts.append(insert) } else { refused.append(file.name) }
            } else {
                refused.append(file.name)
            }
        }
        if !inserts.isEmpty { editor.insert(inserts.joined(separator: "\n\n")) }
        if !refused.isEmpty { fail("Quill couldn't add \(refused.joined(separator: ", ")). Drop images, Markdown, or text files.") }
    }

    private func saveImage(_ raw: String, named name: String, mime: String, in folder: URL) -> String? {
        guard raw.hasPrefix("data:"), let comma = raw.firstIndex(of: ","), raw[..<comma].hasSuffix(";base64"),
              let data = Data(base64Encoded: String(raw[raw.index(after: comma)...])), !data.isEmpty else { return nil }
        let given = (name as NSString).pathExtension.lowercased()
        let typed = UTType(mimeType: mime)?.preferredFilenameExtension
        let ext = Embeds.images.contains(given) ? given : typed.flatMap { Embeds.images.contains($0) ? $0 : nil }
        guard let ext else { return nil }
        var stem = Self.clean((name as NSString).deletingPathExtension, joining: "-")
        if stem.isEmpty || stem.lowercased() == "image" || stem.lowercased() == "pasted-image" {
            let format = DateFormatter()
            format.locale = Locale(identifier: "en_US_POSIX")
            format.dateFormat = "yyyy-MM-dd-HHmmss"
            stem = "pasted-\(format.string(from: .now))"
        }
        let assets = folder.appending(path: "assets")
        let saved = write(data, stem: stem, ext: ext, in: assets, joining: "-")
        if saved != nil { Embeds.noticed([assets.appending(path: saved!).path], root: vault) }
        return saved
    }

    private func place(_ text: String, named name: String, beside note: URL) -> String? {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["md", "markdown", "mdown"].contains(ext) {
            if let known = notes.first(where: { $0.url.lastPathComponent == name && (try? String(contentsOf: $0.url, encoding: .utf8)) == text }) {
                return "[[\(link(to: known.url))]]"
            }
            var stem = Self.clean((name as NSString).deletingPathExtension, joining: " ")
            if stem.isEmpty { stem = "Dropped note" }
            let folder = note.deletingLastPathComponent()
            guard let saved = write(Data(text.utf8), stem: stem, ext: "md", in: folder, joining: " ") else { return nil }
            let url = folder.appending(path: saved)
            notes.insert(Note(url: url, modified: .now), at: 0)
            return "[[\(link(to: url))]]"
        }
        guard !text.isEmpty else { return nil }
        if ext == "txt" || ext.isEmpty { return text }
        var fence = "```"
        while text.contains(fence) { fence += "`" }
        return "\(fence)\(ext)\n\(text)\(text.hasSuffix("\n") ? "" : "\n")\(fence)"
    }

    private func link(to url: URL) -> String {
        let title = url.deletingPathExtension().lastPathComponent
        let twins = notes.filter { $0.title.caseInsensitiveCompare(title) == .orderedSame && $0.url.standardizedFileURL != url.standardizedFileURL }
        let root = vault.standardizedFileURL.path
        let path = url.standardizedFileURL.deletingPathExtension().path
        return twins.isEmpty || !path.hasPrefix(root + "/") ? title : String(path.dropFirst(root.count + 1))
    }

    nonisolated static func clean(_ name: String, joining separator: String) -> String {
        let kept = String(name.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : " " })
        return String(kept.split(separator: " ").joined(separator: separator).prefix(60))
    }

    private func write(_ data: Data, stem: String, ext: String, in folder: URL, joining separator: String) -> String? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for n in 1...999 {
            let name = n == 1 ? "\(stem).\(ext)" : "\(stem)\(separator)\(n).\(ext)"
            do {
                try data.write(to: folder.appending(path: name), options: .withoutOverwriting)
                return name
            } catch CocoaError.fileWriteFileExists {
                continue
            } catch {
                return nil
            }
        }
        return nil
    }

    func search(_ query: String) {
        seeking?.cancel()
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            found = nil
            return
        }
        let notes = notes
        let index = index
        seeking = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let hits = await index.hits(query, in: notes)
            guard !Task.isCancelled else { return }
            self?.found = (query, hits)
        }
    }

    func matches(_ query: String) -> [Hit] {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        let titled = SearchIndex.titled(query, in: notes)
        guard let found, found.query == query else { return titled }
        return titled + found.hits.filter { hit in notes.contains { $0.url == hit.id } && !titled.contains { $0.id == hit.id } }
    }

    private func unwatch() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    private func watch() {
        let paths = [vault.path, desk.path] as CFArray
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let ws = Unmanaged<Workspace>.fromOpaque(info).takeUnretainedValue()
            let changed = (unsafeBitCast(paths, to: NSArray.self) as? [String]) ?? []
            let moved = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
            let lost = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
            let reshaped = (0..<count).filter { flags[$0] & moved != 0 && $0 < changed.count }.map { changed[$0] }
            let rescan = (0..<count).contains { flags[$0] & lost != 0 }
            let folder = UInt32(kFSEventStreamEventFlagItemIsDir)
            let listed = rescan || (0..<count).contains { i in
                guard i < changed.count else { return false }
                let url = URL(fileURLWithPath: changed[i])
                guard !url.pathComponents.contains(where: { $0.hasPrefix(".") || Workspace.skipped.contains($0) }) else { return false }
                return url.pathExtension.lowercased() == "md" || (flags[i] & folder != 0 && flags[i] & moved != 0)
            }
            MainActor.assumeIsolated {
                if rescan { Embeds.forget(ws.vault) } else { Embeds.noticed(reshaped, root: ws.vault) }
                let desk = ws.desk.resolvingSymlinksInPath().path
                if changed.contains(where: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.hasPrefix(desk) }) { ws.reconcileDesk() }
                if changed.contains(where: { !URL(fileURLWithPath: $0).resolvingSymlinksInPath().path.hasPrefix(desk) }) {
                    ws.reconcileVault()
                    if listed { ws.refreshLater() }
                    ws.refreshEmbeds(changed)
                }
            }
        }
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes
        guard let s = FSEventStreamCreate(nil, callback, &context, paths, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.03, FSEventStreamCreateFlags(flags))
        else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }
}

enum Log {
    static let cap = 5_000_000
    static let dir: URL = {
        let d = ProcessInfo.processInfo.environment["QUILL_SUPPORT"] == nil
            ? FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appending(path: "Logs/Quill")
            : Ledger.dir
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static let lock = NSLock()

    static func append(_ data: Data, to name: String) {
        append(data, to: dir.appending(path: name))
    }

    static func append(_ data: Data, to file: URL) {
        lock.withLock {
            let fm = FileManager.default
            let size = (try? fm.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            if size > 0, size + data.count > cap {
                let old = file.appendingPathExtension("1")
                try? fm.removeItem(at: old)
                try? fm.moveItem(at: file, to: old)
            }
            if let h = try? FileHandle(forWritingTo: file) {
                _ = try? h.seekToEnd()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: file)
            }
        }
    }

    static func turn(words: String, agent: String, total: Double, firstChange: Double?) {
        let line = "\(ISO8601DateFormatter().string(from: Date()))\t\(agent)\t\(String(format: "%.2f", total))\t\(firstChange.map { String(format: "%.2f", $0) } ?? "-")\t\(words.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " "))\n"
        append(Data(line.utf8), to: "turns.tsv")
    }
}
