import AppKit
import Foundation
import Testing
import QuillCore
@testable import Quill

@MainActor
class ScriptedAgent: Agent {
    let canEditFiles = true
    let conversation: String? = "scripted"
    let model: ModelChoice? = nil
    let models: [ModelChoice] = []
    var edits: [(String) -> String]
    var reply = "Tightened the opening."
    var prompts: [String] = []
    var links: [[URL]] = []
    var pause: Duration = .zero
    var cancels = 0
    var finished = 0
    private var stopped = false

    init(_ edits: [(String) -> String]) {
        self.edits = edits
    }

    func prepare(cwd: URL, readable: [URL]) async throws {}
    func choose(model: String) async throws {}
    func shutdown() {}

    func cancel() {
        cancels += 1
        stopped = true
    }

    func send(_ prompt: String, file: URL?, base: String, links: [URL], events: @escaping @MainActor (AgentEvent) -> Void) async throws {
        stopped = false
        prompts.append(prompt)
        self.links.append(links)
        guard let file, !edits.isEmpty else { return }
        let edit = edits.removeFirst()
        try await Task.sleep(for: pause)
        if stopped { throw CancellationError() }
        let text = try String(contentsOf: file, encoding: .utf8)
        try edit(text).write(to: file, atomically: true, encoding: .utf8)
        try await Task.sleep(for: .milliseconds(200))
        if stopped { throw CancellationError() }
        events(.text(reply))
        finished += 1
    }
}

@MainActor
@Suite(.serialized)
struct LoopTests {
    nonisolated static let support = ProcessInfo.processInfo.environment["QUILL_SUPPORT"]
    static var windows: [NSWindow] = []
    nonisolated static let original = "# Lumen\n\nWe are basically trying to kind of build a tool that maybe helps people write better, in a way.\n\nWriters lose hours to editing.\n"

    func setup(_ agent: ScriptedAgent) async throws -> (Workspace, Page, URL) {
        #expect(Ledger.dir.path == Self.support)
        let vault = FileManager.default.temporaryDirectory.appending(path: "quill-loop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let note = vault.appending(path: "pitch.md")
        try Self.original.write(to: note, atomically: true, encoding: .utf8)
        let ws = Workspace(vault: vault)
        let text = Page()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = text
        Self.windows.append(window)
        for _ in 0..<200 where !text.ready { try await Task.sleep(for: .milliseconds(20)) }
        ws.attach(text)
        ws.replace(agent)
        ws.start()
        ws.open(note)
        return (ws, text, note)
    }

    func settle(_ ws: Workspace) async {
        for _ in 0..<200 where ws.busy { try? await Task.sleep(for: .milliseconds(50)) }
        await ws.editor?.settled()
        try? await Task.sleep(for: .milliseconds(50))
    }

    func until(_ done: () -> Bool) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(done())
    }

    @Test(.enabled(if: support != nil && ProcessInfo.processInfo.environment["QUILL_CREW"] != nil), .timeLimit(.minutes(8)))
    func liveCrewFillsAnOutlineFromALink() async throws {
        let outline = "# Event ideas\n\nBrief: https://lu.ma/dm9hcg5q\n\n## Ideas\n\n- Scent personality quiz at check-in\n  - Pros:\n  - Cons:\n-\n  - Pros:\n  - Cons:\n-\n  - Pros:\n  - Cons:\n"
        let (ws, text, note) = try await setup(ScriptedAgent([]))
        defer { ws.quit() }
        ws.agentID = "codex"
        ws.agentID = "claude"
        try outline.write(to: note, atomically: true, encoding: .utf8)
        ws.open(note)
        text.load(outline)
        ws.crew = ["codex"]
        defer { ws.crew = [] }
        ws.ask("fill in the ideas with pros and cons for this event")
        for _ in 0..<9000 where ws.busy { try? await Task.sleep(for: .milliseconds(50)) }
        await ws.editor?.settled()
        Swift.print("<<<\(text.text)>>>\nBY \(ws.review.hunks.map { ($0.by ?? "-") + ": " + $0.new.prefix(60) })\nPHASE \(ws.phase)")
        if case .said(let s) = ws.phase, s.contains("couldn't answer") {
            Swift.print("CREW MATE UNAVAILABLE: \(s)")
        } else {
            #expect(Set(ws.review.hunks.compactMap(\.by)).count == 2)
        }
        #expect(text.text.contains("- Scent personality quiz at check-in"))
    }

    @Test(.enabled(if: support != nil)) func aCrewMateThatFailsIsNamedInTheReply() async throws {
        final class Broke: ScriptedAgent {
            override func send(_ prompt: String, file: URL?, base: String, links: [URL], events: @escaping @MainActor (AgentEvent) -> Void) async throws {
                throw NSError(domain: "codex", code: 1, userInfo: [NSLocalizedDescriptionKey: "You’ve hit your usage limit. Upgrade to Pro"])
            }
        }
        let lead = ScriptedAgent([{ $0.replacingOccurrences(of: "Writers lose hours to editing.", with: "Writers lose hours to editing. Quill gives them back.") }])
        let (ws, _, _) = try await setup(lead)
        defer { ws.quit() }
        ws.crew = ["codex"]
        ws.mates["codex"] = Broke([])
        defer { ws.crew = [] }
        ws.ask("add a line")
        await settle(ws)
        guard case .said(let s) = ws.phase else {
            Issue.record("no reply: \(ws.phase)")
            return
        }
        #expect(s.hasSuffix("Codex couldn't answer: You’ve hit your usage limit."))
        #expect(ws.review.hunks.count == 1)
    }

    @Test(.enabled(if: support != nil)) func crewAnswersStackSignedUnderTheWritersOutline() async throws {
        let outline = "# Hackathon ideas\n\n- AR study buddy\n  - Pros: works offline\n  - Cons:\n-\n"
        let lead = ScriptedAgent([{ $0.replacingOccurrences(of: "\n-\n", with: "\n- Voice-first lecture notes\n  - Pros: hands-free\n") }])
        let mate = ScriptedAgent([{ $0.replacingOccurrences(of: "\n-\n", with: "\n- Peer-review marketplace\n  - Pros: network effects\n") }])
        let (ws, text, note) = try await setup(lead)
        defer { ws.quit() }
        try outline.write(to: note, atomically: true, encoding: .utf8)
        ws.open(note)
        text.load(outline)
        ws.crew = ["codex"]
        ws.mates["codex"] = mate
        defer { ws.crew = [] }
        ws.ask("fill in more ideas with pros and cons")
        await settle(ws)
        #expect(text.text.contains("- AR study buddy\n  - Pros: works offline"))
        #expect(text.text.contains("- Voice-first lecture notes"))
        #expect(text.text.contains("- Peer-review marketplace"))
        let by = Set(ws.review.hunks.compactMap(\.by))
        #expect(by == ["Claude Code", "Codex"])
        #expect(lead.prompts.first?.contains("Other co-writers (Codex)") == true)
        #expect(mate.prompts.first?.contains("Other co-writers (Claude Code)") == true)
        #expect(mate.prompts.first?.contains("fill those slots in place") == true)
    }

    static let sentence = "We are basically trying to kind of build a tool that maybe helps people write better, in a way."
    static let lead = "We build a tool that helps people write better."
    static let mate = "We are building a writing tool."

    func secondOpinion(_ mate: String = Self.mate) async throws -> (Workspace, Page, URL, Hunk) {
        let lead = ScriptedAgent([{ $0.replacingOccurrences(of: Self.sentence, with: Self.lead).replacingOccurrences(of: "lose hours", with: "lose days") }])
        let other = ScriptedAgent([{ $0.replacingOccurrences(of: Self.sentence, with: mate) }])
        let (ws, text, note) = try await setup(lead)
        ws.crew = ["codex"]
        ws.mates["codex"] = other
        ws.ask("make the first sentence confident")
        await settle(ws)
        ws.crew = []
        let first = try #require(ws.review.hunks.min { $0.range.location < $1.range.location })
        return (ws, text, note, first)
    }

    @Test(.enabled(if: support != nil)) func twoMatesRewritingOneSentenceGiveOneChangeWithTwoVersions() async throws {
        let (ws, text, _, h) = try await secondOpinion()
        defer { ws.quit() }
        #expect(ws.review.hunks.count == 2)
        #expect(h.versions.map(\.by) == ["Claude Code", "Codex"])
        #expect(h.shown == 0 && h.by == "Claude Code")
        #expect(text.text.contains(Self.lead))
        #expect(ws.focused?.id == h.id)
        #expect(ws.flip(true))
        await until { text.text.contains(Self.mate) }
        await text.settled()
        let flipped = try #require(ws.review.hunk(h.id))
        #expect(flipped.by == "Codex" && flipped.shown == 1)
        #expect(text.buffer.substring(with: flipped.range) == flipped.new)
        let later = try #require(ws.review.hunks.first { $0.id != h.id })
        #expect(text.buffer.substring(with: later.range) == "days")
        #expect(ws.review.accepted(text.text) == Self.original)
    }

    @Test(.enabled(if: support != nil)) func keepingAFlippedChangeSavesTheShownVersionAndRecordsItsAuthor() async throws {
        let (ws, text, note, h) = try await secondOpinion()
        defer { ws.quit() }
        text.flip(h.id, to: 1)
        await until { text.text.contains(Self.mate) }
        await text.settled()
        ws.keep()
        ws.flushSave()
        let disk = try String(contentsOf: note, encoding: .utf8)
        #expect(disk.contains(Self.mate) && !disk.contains(Self.lead) && disk.contains("lose days"))
        let record = try #require(Ledger.read(TurnRecord.self, from: Ledger.turns).last)
        let chosen = try #require(record.exchanges.first { $0.offered != nil })
        #expect(chosen.by == "Codex")
        #expect(chosen.offered == ["Claude Code", "Codex"])
        #expect(chosen.outcome == .kept)
        let events = Ledger.read(EventRecord.self, from: Ledger.events)
        #expect(events.last { $0.event == "version-kept" }?.detail == "Codex of Claude Code, Codex")
    }

    @Test(.enabled(if: support != nil)) func revertingAFlippedChangeRestoresTheOriginal() async throws {
        let (ws, text, note, h) = try await secondOpinion()
        defer { ws.quit() }
        text.flip(h.id, to: 1)
        await until { text.text.contains(Self.mate) }
        await text.settled()
        ws.revert()
        await until { text.text == Self.original }
        ws.flushSave()
        #expect(try String(contentsOf: note, encoding: .utf8) == Self.original)
    }

    @Test(.enabled(if: support != nil)) func undoTakesBackTheFlipAndThenTheWholeRequest() async throws {
        let (ws, text, _, h) = try await secondOpinion()
        defer { ws.quit() }
        text.flip(h.id, to: 1)
        await until { text.text.contains(Self.mate) }
        await text.settled()
        text.undo(nil)
        await until { text.text.contains(Self.lead) }
        #expect(ws.review.hunk(h.id)?.shown == 0)
        text.undo(nil)
        await until { text.text == Self.original }
        #expect(ws.review.isEmpty)
    }

    @Test(.enabled(if: support != nil)) func theSameAnswerFromTwoMatesIsOneChangeCreditedToBoth() async throws {
        let (ws, text, _, h) = try await secondOpinion(Self.lead)
        defer { ws.quit() }
        #expect(text.text.contains(Self.lead))
        let hunks = ws.review.hunks.sorted { $0.range.location < $1.range.location }
        #expect(hunks.allSatisfy { $0.versions.isEmpty })
        #expect(h.by == "Claude Code and Codex")
        #expect(hunks.dropLast().allSatisfy { $0.by == "Claude Code and Codex" })
        #expect(hunks.last?.by == "Claude Code")
    }

    @Test(.enabled(if: support != nil)) func keptChangesReachTheVaultOnlyAfterReview() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "We are basically trying to kind of build a tool that maybe helps", with: "We build a tool that helps") }])
        let (ws, text, note) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("make the first sentence confident")
        await settle(ws)
        #expect(!ws.busy)
        #expect(text.text.contains("We build a tool that helps"))
        #expect(!ws.review.isEmpty)
        ws.flushSave()
        #expect(try String(contentsOf: note, encoding: .utf8) == Self.original)
        #expect(agent.prompts.first?.contains(ws.desk.path) == true)

        ws.keep()
        ws.flushSave()
        #expect(ws.review.isEmpty)
        #expect(try String(contentsOf: note, encoding: .utf8).contains("We build a tool that helps"))
        let record = Ledger.read(TurnRecord.self, from: Ledger.turns).last
        #expect(record?.request == "make the first sentence confident")
        #expect(record?.exchanges.allSatisfy { $0.outcome == .kept } == true)
    }

    @Test(.enabled(if: support != nil)) func keepAllSavesTheNoteWithoutAnotherEdit() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "We are basically trying to kind of build a tool that maybe helps", with: "We build a tool that helps") }])
        let (ws, _, note) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("make the first sentence confident")
        await settle(ws)
        ws.keep()
        try await Task.sleep(for: .milliseconds(900))
        #expect(try String(contentsOf: note, encoding: .utf8).contains("We build a tool that helps"))
    }

    @Test(.enabled(if: support != nil)) func theTimingLogFollowsTheSupportFolder() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "We are basically trying to kind of build a tool that maybe helps", with: "We build a tool that helps") }])
        let (ws, _, _) = try await setup(agent)
        defer { ws.quit() }
        let marker = "timing \(UUID().uuidString)"
        ws.ask(marker)
        await settle(ws)
        let log = (try? String(contentsOf: Ledger.dir.appending(path: "turns.tsv"), encoding: .utf8)) ?? ""
        #expect(log.contains(marker))
    }

    @Test(.enabled(if: support != nil)) func twoWindowsWithTheSameNoteNameNeverShareAWorkingCopy() async throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "quill-two-\(UUID().uuidString)")
        var opened: [(Workspace, Page, ScriptedAgent, URL)] = []
        for (name, phrase) in [("site", "SITE"), ("api", "API")] {
            let root = base.appending(path: name)
            let folder = root.appending(path: "docs")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let note = folder.appending(path: "architecture.md")
            try Self.original.write(to: note, atomically: true, encoding: .utf8)
            let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "Writers lose hours", with: "\(phrase) writers lose hours") }])
            let ws = Workspace(vault: root, home: false)
            let text = Page()
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = text
            Self.windows.append(window)
            for _ in 0..<200 where !text.ready { try await Task.sleep(for: .milliseconds(20)) }
            ws.attach(text)
            ws.replace(agent)
            ws.start()
            ws.open(note)
            opened.append((ws, text, agent, note))
        }
        defer { opened.forEach { $0.0.quit() } }
        for (ws, _, _, _) in opened { ws.ask("tighten it") }
        for (ws, _, _, _) in opened { await settle(ws) }
        let (site, api) = (opened[0], opened[1])
        #expect(site.1.text.contains("SITE writers lose hours") && !site.1.text.contains("API"))
        #expect(api.1.text.contains("API writers lose hours") && !api.1.text.contains("SITE"))
        #expect(site.0.desk != api.0.desk)
        let sitePrompt = try #require(site.2.prompts.first)
        #expect(sitePrompt.contains("The note lives in \(site.3.deletingLastPathComponent().path), inside \(base.appending(path: "site").path)"))
        #expect(sitePrompt.contains(site.0.desk.path))
        #expect(!sitePrompt.contains(api.0.desk.path))
    }

    static let six = (1...6).map { "Line \($0) is basically fine." }.joined(separator: "\n\n") + "\n"

    func sixChanges(pause: Duration = .zero) async throws -> (Workspace, Page) {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "basically fine", with: "fine") }])
        agent.pause = pause
        let (ws, text, note) = try await setup(agent)
        try Self.six.write(to: note, atomically: true, encoding: .utf8)
        ws.open(note)
        text.load(Self.six)
        await until { text.text == Self.six }
        return (ws, text)
    }

    @Test(.enabled(if: support != nil)) func sixChangesAreDecidedBySixKeys() async throws {
        let (ws, text) = try await sixChanges()
        defer { ws.quit() }
        ws.ask("cut the hedges")
        await settle(ws)
        #expect(ws.review.hunks.count == 6)
        #expect(ws.focused?.id == ws.review.hunks.min { $0.range.location < $1.range.location }?.id)
        for _ in 0..<6 {
            let focused = try #require(ws.focused)
            ws.keep([focused])
        }
        #expect(ws.review.isEmpty)
        #expect(ws.phase == .decided("6 kept"))
        #expect(!text.text.contains("basically"))
    }

    @Test(.enabled(if: support != nil)) func theLastDecisionSaysWhatHappened() async throws {
        let (ws, _) = try await sixChanges()
        defer { ws.quit() }
        ws.ask("cut the hedges")
        await settle(ws)
        for i in 0..<6 {
            let focused = try #require(ws.focused)
            if i == 2 { ws.revert([focused]) } else { ws.keep([focused]) }
            #expect(ws.phase != .decided("5 kept, 1 reverted") || i == 5)
        }
        #expect(ws.phase == .decided("5 kept, 1 reverted"))
    }

    @Test(.enabled(if: support != nil)) func typingDuringTheRequestKeepsTheCaret() async throws {
        let (ws, text) = try await sixChanges(pause: .milliseconds(300))
        defer { ws.quit() }
        ws.ask("cut the hedges")
        let end = text.buffer.length
        _ = try await text.evaluateJavaScript("quill.view.dispatch({changes: {from: \(end), insert: 'Typed.'}, selection: {anchor: \(end + 6)}, userEvent: 'input.type'})")
        await settle(ws)
        #expect(ws.review.hunks.count == 6)
        #expect(ws.focused == nil)
        #expect(text.selectedRange().location == text.buffer.length)
    }

    @Test(.enabled(if: support != nil)) func oneUndoTakesBackAWholeTurn() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "basically ", with: "").replacingOccurrences(of: "maybe ", with: "").replacingOccurrences(of: ", in a way", with: "") }])
        let (ws, text, note) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("cut the hedges")
        await settle(ws)
        #expect(ws.review.hunks.count >= 2)
        text.undo(nil)
        await until { text.text == Self.original }
        #expect(ws.review.isEmpty)
        text.redo(nil)
        await until { !text.text.contains("basically") }
        #expect(!ws.review.isEmpty)
        ws.revert()
        await until { text.text == Self.original }
        ws.flushSave()
        #expect(text.text == Self.original)
        #expect(try String(contentsOf: note, encoding: .utf8) == Self.original)
    }

    @Test(.enabled(if: support != nil)) func typingDuringATurnSurvivesTheAgentsEdit() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "We are basically trying to kind of build", with: "We build") }])
        let (ws, text, _) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("tighten")
        let end = text.buffer.length
        _ = try await text.evaluateJavaScript("quill.view.dispatch({changes: {from: \(end), insert: 'A line I typed.\\n'}, userEvent: 'input.type'})")
        await settle(ws)
        #expect(text.text.contains("We build a tool"))
        #expect(text.text.hasSuffix("A line I typed.\n"))
        #expect(ws.review.accepted(text.text) == Self.original + "A line I typed.\n")
    }

    @Test(.enabled(if: support != nil)) func heldEditIsRetriedThenFlagged() async throws {
        let bad: (String) -> String = { $0.replacingOccurrences(of: "We are basically trying to kind of build a tool", with: "We build more than a tool — not just an editor") }
        let agent = ScriptedAgent([bad, bad])
        let (ws, text, _) = try await setup(agent)
        let polish = ws.prosePolish
        defer { ws.quit(); ws.prosePolish = polish }
        ws.prosePolish = true
        ws.ask("make it punchy")
        await settle(ws)
        #expect(agent.prompts.count == 2)
        #expect(agent.prompts.last?.contains("did not apply your last edit") == true)
        #expect(text.text.contains("not just an editor"))
        #expect(ws.review.hunks.contains { !$0.flags.isEmpty })
    }

    @Test(.enabled(if: support != nil)) func revertingOneChangeLeavesTheOther() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "basically trying to kind of build", with: "building").replacingOccurrences(of: "lose hours", with: "lose days") }])
        let (ws, text, note) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("tighten")
        await settle(ws)
        #expect(ws.review.hunks.count == 2)
        let first = ws.review.hunks[0]
        ws.revert([first])
        await until { text.text.contains("basically trying to kind of build") }
        ws.keep()
        ws.flushSave()
        let saved = try String(contentsOf: note, encoding: .utf8)
        #expect(saved.contains("basically trying to kind of build"))
        #expect(saved.contains("lose days"))
        #expect(saved == text.text)
    }

    final class Stubborn: ScriptedAgent {
        var waits: [Duration] = []

        override func cancel() {}

        override func send(_ prompt: String, file: URL?, base: String, links: [URL], events: @escaping @MainActor (AgentEvent) -> Void) async throws {
            prompts.append(prompt)
            let wait = waits.removeFirst(), edit = edits.removeFirst()
            await Task.detached { try? await Task.sleep(for: wait) }.value
            if let file, let text = try? String(contentsOf: file, encoding: .utf8) { try? edit(text).write(to: file, atomically: true, encoding: .utf8) }
            await Task.detached { try? await Task.sleep(for: .milliseconds(700)) }.value
            events(.text(reply))
        }
    }

    @Test(.enabled(if: support != nil)) func aStoppedRequestNeverLandsInTheNextOne() async throws {
        let agent = Stubborn([
            { $0.replacingOccurrences(of: "Writers lose hours", with: "OLD writers lose hours") },
            { $0.replacingOccurrences(of: "basically ", with: "") },
        ])
        agent.waits = [.milliseconds(300), .zero]
        let (ws, text, _) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("first")
        await until { agent.prompts.count == 1 }
        ws.cancelTurn()
        ws.ask("second")
        await settle(ws)
        #expect(agent.prompts.count == 2)
        #expect(!text.text.contains("basically"))
        #expect(!text.text.contains("OLD"))
        #expect(ws.review.hunks.allSatisfy { !$0.new.contains("OLD") })
    }

    final class Deaf: ScriptedAgent {
        override func cancel() {}
    }

    @Test(.enabled(if: support != nil)) func stopEndsARequestStillWaitingForItsFirstByte() async throws {
        let agent = Deaf([{ $0.replacingOccurrences(of: "basically ", with: "") }])
        agent.pause = .milliseconds(600)
        let (ws, text, _) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("tighten")
        await until { agent.prompts.count == 1 }
        ws.cancelTurn()
        try await Task.sleep(for: .milliseconds(1200))
        #expect(agent.finished == 0)
        #expect(text.text == Self.original)
        #expect(ws.phase == .idle)
    }

    final class LateBroke: ScriptedAgent {
        override func cancel() {}

        override func send(_ prompt: String, file: URL?, base: String, links: [URL], events: @escaping @MainActor (AgentEvent) -> Void) async throws {
            prompts.append(prompt)
            await Task.detached { try? await Task.sleep(for: .milliseconds(300)) }.value
            throw NSError(domain: "codex", code: 1, userInfo: [NSLocalizedDescriptionKey: "You’ve hit your usage limit. Upgrade to Pro"])
        }
    }

    @Test(.enabled(if: support != nil)) func aStoppedCrewMateStaysOutOfTheNextReply() async throws {
        let cut: (String) -> String = { $0.replacingOccurrences(of: "basically ", with: "") }
        let lead = ScriptedAgent([cut, cut])
        lead.pause = .milliseconds(600)
        let mate = LateBroke([])
        let (ws, text, _) = try await setup(lead)
        defer { ws.quit() }
        ws.crew = ["codex"]
        ws.mates["codex"] = mate
        defer { ws.crew = [] }
        ws.ask("add a line")
        await until { mate.prompts.count == 1 }
        ws.cancelTurn()
        ws.crew = []
        ws.ask("cut basically")
        await settle(ws)
        #expect(!text.text.contains("basically"))
        guard case .said(let s) = ws.phase else {
            Issue.record("no reply: \(ws.phase)")
            return
        }
        #expect(!s.contains("couldn't answer"))
    }

    final class Failing: ScriptedAgent {
        var errors: [Error] = []

        override func send(_ prompt: String, file: URL?, base: String, links: [URL], events: @escaping @MainActor (AgentEvent) -> Void) async throws {
            guard errors.isEmpty else {
                prompts.append(prompt)
                throw errors.removeFirst()
            }
            try await super.send(prompt, file: file, base: base, links: links, events: events)
        }
    }

    @Test(.enabled(if: support != nil)) func aDroppedRequestCanBeSentAgain() async throws {
        let agent = Failing([{ $0.replacingOccurrences(of: "basically ", with: "") }])
        agent.errors = [AgentError(message: "The connection dropped. Try again.")]
        let (ws, text, _) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("cut the hedges")
        await settle(ws)
        #expect(ws.phase == .failed("The connection dropped. Try again."))
        #expect(ws.recovery == .retry)
        ws.recover()
        await settle(ws)
        #expect(agent.prompts.count == 2)
        #expect(agent.prompts.allSatisfy { $0.contains("\"cut the hedges\"") })
        #expect(!text.text.contains("basically"))
        #expect(ws.recovery == .none)
    }

    @Test(.enabled(if: support != nil)) func eachFailureOffersTheStepThatFitsIt() async throws {
        let agent = Failing([])
        agent.errors = [failure("Please log in first."), failure("You've hit your usage limit."),
                        AgentError(message: "Add your API key in Settings.", recovery: .settings), AgentError(message: "Claude declined that one.", recovery: .none)]
        let (ws, _, _) = try await setup(agent)
        defer { ws.quit() }
        var seen: [Recovery] = []
        for _ in 0..<4 {
            ws.ask("tighten")
            await settle(ws)
            seen.append(ws.recovery)
        }
        #expect(ws.fallback != nil)
        #expect(seen == [.signIn, .another, .settings, .none])
    }

    @Test(.enabled(if: support != nil)) func onlyLinksTheWriterPointsAtAreRead() async throws {
        let brief = URL(string: "https://93.184.216.34/brief")!, other = URL(string: "https://nothing.invalid/other")!, asked = URL(string: "https://93.184.216.34/asked")!
        let linked = "# Lumen\n\nBrief: \(brief.absoluteString)\n\nOther: \(other.absoluteString)\n"
        let agent = ScriptedAgent([{ $0 }, { $0 }])
        let (ws, text, note) = try await setup(agent)
        defer { ws.quit() }
        try linked.write(to: note, atomically: true, encoding: .utf8)
        text.load(linked)
        let doc = text.buffer
        text.setSelectedRange(NSRange(location: doc.range(of: "Brief").location + 2, length: 0))
        #expect(ws.reads(for: "use the brief") == Reads(place: .paragraph(doc.range(of: "Brief: \(brief.absoluteString)")), links: [brief]))
        #expect(ws.reads(for: "and \(asked.absoluteString)").links == [asked, brief])
        let picked = doc.range(of: "Other: \(other.absoluteString)")
        text.setSelectedRange(picked)
        #expect(ws.reads(for: "fix this") == Reads(place: .selection(picked), links: [other]))
        #expect(ws.reads(for: "fix this").hosts == ["nothing.invalid"])
        text.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(ws.reads(for: "tighten") == Reads(place: .note, links: []))

        Links.cache[brief] = (Links.Page(url: brief, text: "Theme: climate. Teams of four."), .now)
        defer { Links.cache[brief] = nil }
        text.setSelectedRange(NSRange(location: doc.range(of: "Brief").location + 2, length: 0))
        ws.ask("use the brief")
        await settle(ws)
        let first = try #require(agent.prompts.first)
        #expect(first.contains("<source url=\"\(brief.absoluteString)\">\nTheme: climate. Teams of four.\n</source>"))
        #expect(!first.contains("Quill couldn't open"))
        #expect(agent.links.first == [brief])
        #expect(first.contains("<paragraph>\nBrief: \(brief.absoluteString)\n</paragraph>"))
        #expect(ws.sources == [brief])

        ws.exclude(brief)
        #expect(ws.excluded == [brief])
        ws.ask("use the brief")
        await settle(ws)
        #expect(agent.prompts.count == 2)
        #expect(agent.prompts.last?.contains("<web>") == false)
        #expect(agent.links.last == [])
        #expect(ws.excluded.isEmpty)
    }

    @Test(.enabled(if: support != nil)) func learningOffLeavesTheFolderUnread() async throws {
        let before = Prefs.learn
        Prefs.learn = false
        defer { Prefs.learn = before }
        let (ws, _, _) = try await setup(ScriptedAgent([]))
        defer { ws.quit() }
        try await Task.sleep(for: .milliseconds(600))
        #expect(!FileManager.default.fileExists(atPath: ws.keeper.url.path))
    }

    @Test(.enabled(if: support != nil)) func turningLearningOffStopsAMeasureInFlight() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "quill-learn-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try String(repeating: "We ship small tools that help people write. ", count: 40).write(to: vault.appending(path: "a.md"), atomically: true, encoding: .utf8)
        let ws = Workspace(vault: vault)
        ws.learn = true
        defer { ws.learn = true }
        let measuring = Task { await ws.measure() }
        ws.learn = false
        #expect(!Prefs.learn)
        _ = await measuring.value
        #expect(!FileManager.default.fileExists(atPath: ws.keeper.url.path))
        ws.learn = true
        await ws.measure()
        #expect(FileManager.default.fileExists(atPath: ws.keeper.url.path))
    }

    nonisolated static let noted = #"<notes>[{"quote": "basically trying to kind of build", "lens": "Cut", "note": "Cut the hedges."}]</notes>"#

    func notesOnlyHolds(_ ws: Workspace, _ text: Page, _ agent: ScriptedAgent) {
        #expect(agent.prompts.last?.contains("They asked for notes only. Don't edit the note.") == true)
        #expect(text.text == Self.original)
        #expect(ws.review.isEmpty)
        #expect(ws.margin.map(\.note) == ["Cut the hedges."])
        #expect(ws.phase == .said("One note in the margin."))
    }

    @Test(.enabled(if: support != nil)) func sayingJustNotesLeavesTheTextAlone() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "basically ", with: "") }])
        agent.reply = Self.noted
        let (ws, text, _) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("Just notes on the opening")
        await settle(ws)
        notesOnlyHolds(ws, text, agent)
    }

    @Test(.enabled(if: support != nil)) func theCoWriterCanAnswerWithNotes() async throws {
        let agent = ScriptedAgent([{ $0 }])
        agent.reply = Self.noted
        let (ws, text, _) = try await setup(agent)
        defer { ws.quit() }
        ws.ask("what do you think of the opening?")
        await settle(ws)
        #expect(agent.prompts.last?.contains("They asked for notes only") == false)
        #expect(text.text == Self.original)
        #expect(ws.margin.map(\.quote) == ["basically trying to kind of build"])
        #expect(ws.phase == .said("One note in the margin."))
    }

    @Test(.enabled(if: support != nil)) func aLongReplyStaysInTheMarginUntilDismissed() async throws {
        let long = "It lands, but the opening hedges three times before it says anything. Lead with the claim and cut the rest."
        let agent = ScriptedAgent([{ $0 }, { $0 }])
        agent.reply = long
        let (ws, text, _) = try await setup(agent)
        defer { ws.quit() }
        text.setSelectedRange(NSRange(location: text.buffer.range(of: "Writers lose").location + 3, length: 0))
        ws.ask("what do you think?")
        await settle(ws)
        #expect(ws.phase == .said("Answered in the margin."))
        let note = try #require(ws.margin.first)
        #expect(note.reply && note.note == long && note.quote == "Writers lose hours to editing.")
        ws.phase = .idle
        try await type(text, "Today, ", at: text.buffer.range(of: "Writers lose").location)
        ws.edited()
        #expect(ws.margin.first?.note == long)
        #expect(ws.margin.first?.range == text.buffer.range(of: "Writers lose hours to editing."))
        ws.margin.removeAll()
        ws.reopen()
        #expect(ws.margin.first?.note == long)
        agent.reply = "Cut the hedges."
        ws.ask("and now?")
        await settle(ws)
        #expect(ws.phase == .said("Cut the hedges."))
        #expect(ws.margin.isEmpty)
    }

    @Test(.enabled(if: support != nil)) func whatQuillLearnedShowsAndCanBeUndone() async throws {
        let (ws, _, _) = try await setup(ScriptedAgent([]))
        defer { ws.quit() }
        ws.keeper.onLearned?(["Cut hedges."])
        #expect(ws.learned == ["Cut hedges."])
        ws.forgetLearned()
        #expect(ws.learned.isEmpty)
    }

    @Test(.enabled(if: support != nil)) func eachFailureNamesItsOneAction() async throws {
        let (ws, _, _) = try await setup(ScriptedAgent([]))
        defer { ws.quit() }
        var opened: [Pane?] = []
        ws.showSettings = { opened.append($0) }
        let named: [(Recovery, String?)] = [(.none, nil), (.retry, "Try again"), (.another, nil), (.signIn, "Sign in"), (.settings, "Open Settings")]
        for (recovery, label) in named {
            ws.fail("It stopped.", recovery: recovery)
            #expect(ws.action == (recovery == .another ? ws.fallback.map { "Ask \($0.name)" } : label))
        }
        for recovery in [Recovery.signIn, .settings] {
            ws.fail("It stopped.", recovery: recovery)
            ws.act()
            #expect(ws.phase == .idle)
        }
        #expect(opened == [.cowriters, .cowriters])
        ws.fail("Quill needs the microphone to hear you.", remedy: ("Open Settings", { opened.append(nil) }))
        #expect(ws.action == "Open Settings")
        ws.act()
        #expect(opened.count == 3 && ws.phase == .idle)
    }

    func desk(_ agent: ScriptedAgent) async throws -> (EditorController, NSWindow) {
        let vault = FileManager.default.temporaryDirectory.appending(path: "quill-desk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let note = vault.appending(path: "pitch.md")
        try Self.original.write(to: note, atomically: true, encoding: .utf8)
        let editor = EditorController(ws: Workspace(vault: vault))
        let w = ShellTests.desk(editor)
        try await QuillTests.until(8) { editor.text.ready }
        editor.ws.replace(agent)
        editor.ws.start()
        editor.ws.open(note)
        try await QuillTests.until { editor.text.text == Self.original }
        return (editor, w)
    }

    func key(_ w: NSWindow, _ mods: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: w.windowNumber, context: nil,
                         characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
    }

    @Test(.enabled(if: support != nil)) func optionReturnAsksForNotesOnly() async throws {
        let agent = ScriptedAgent([{ $0.replacingOccurrences(of: "basically ", with: "") }])
        agent.reply = Self.noted
        let (editor, w) = try await desk(agent)
        defer { editor.ws.quit(); w.close() }
        editor.chrome.commanding = true
        editor.chrome.draft = "tighten the opening"
        #expect(editor.handle(key(w, .option)) == nil)
        #expect(!editor.chrome.commanding && editor.chrome.draft.isEmpty)
        await settle(editor.ws)
        notesOnlyHolds(editor.ws, editor.text, agent)
    }

    @Test(.enabled(if: support != nil)) func returnTakesTheFailuresNextStep() async throws {
        let (editor, w) = try await desk(ScriptedAgent([]))
        defer { editor.ws.quit(); w.close() }
        var opened: [Pane?] = []
        editor.ws.showSettings = { opened.append($0) }
        #expect(editor.handle(key(w, [])) != nil)
        editor.ws.fail("Add your API key in Settings.", recovery: .settings)
        #expect(editor.handle(key(w, [])) == nil)
        #expect(opened == [.cowriters])
        #expect(editor.ws.phase == .idle)
        editor.ws.fail("Claude declined that one.")
        #expect(editor.handle(key(w, [])) != nil)
    }
}
