import AppKit
import Foundation
import Testing
import QuillCore
@testable import Quill

@MainActor
final class Planner: Agent {
    struct Turn {
        var chunks: [String] = ["Done."]
        var edit: ((String) -> String)?
        var staged: [(String, String)] = []
        var proposed: [(String, String)] = []
        var holds = false
    }

    let canEditFiles = true
    let conversation: String? = "planner"
    let model: ModelChoice? = nil
    let models: [ModelChoice] = []
    var turns: [Turn]
    var prompts: [String] = []
    var efforts: [Effort] = []
    var newFiles: [Bool] = []
    var readable: [URL] = []
    private var stopped = false

    init(_ turns: [Turn]) {
        self.turns = turns
    }

    func prepare(cwd: URL, readable: [URL]) async throws { self.readable = readable }
    func choose(model: String) async throws {}
    func shutdown() {}
    func cancel() { stopped = true }

    func send(_ prompt: String, file: URL?, base: String, links: [URL], events: @escaping @MainActor (AgentEvent) -> Void) async throws {
        Issue.record("sent without an effort level")
    }

    func send(_ prompt: String, file: URL?, base: String, links: [URL], effort: Effort, allowNewFiles: Bool, events: @escaping @MainActor (AgentEvent) -> Void) async throws {
        stopped = false
        prompts.append(prompt)
        efforts.append(effort)
        newFiles.append(allowNewFiles)
        guard let file, !turns.isEmpty else { return }
        let turn = turns.removeFirst()
        for chunk in turn.chunks { events(.text(chunk)) }
        while turn.holds, !stopped { try await Task.sleep(for: .milliseconds(20)) }
        if stopped { throw CancellationError() }
        for (path, content) in turn.staged {
            let target = file.deletingLastPathComponent().appending(path: path)
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: target, atomically: true, encoding: .utf8)
        }
        for (path, content) in turn.proposed { events(.proposedFile(relativePath: path, content: content)) }
        if let edit = turn.edit {
            try edit(try String(contentsOf: file, encoding: .utf8)).write(to: file, atomically: true, encoding: .utf8)
            try await Task.sleep(for: .milliseconds(200))
        }
    }
}

@MainActor
@Suite(.serialized)
struct BrainstormTests {
    nonisolated static let support = ProcessInfo.processInfo.environment["QUILL_SUPPORT"]
    static var windows: [NSWindow] = []
    nonisolated static let original = "# Lumen\n\nWe are building a tool that helps people write better.\n\nWriters lose hours to editing.\n"
    nonisolated static let plan = """
    ## Plan

    First, ship a beta. Then measure it. Then cut what nobody uses. Finally, write it up. After that, rest — briefly.

    - **Beta** on Tuesday
    - Pricing, not just features

    ```swift
    let weeks = 2
    ```

    | Path | Risk |
    |---|---|
    | Beta | low |
    """

    func setup(_ agent: Planner, at folder: String = "") async throws -> (Workspace, Page, URL) {
        #expect(Ledger.dir.path == Self.support)
        let vault = FileManager.default.temporaryDirectory.appending(path: "quill-brain-\(UUID().uuidString)").resolvingSymlinksInPath()
        let home = folder.isEmpty ? vault : vault.appending(path: folder)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let note = home.appending(path: "pitch.md")
        try Self.original.write(to: note, atomically: true, encoding: .utf8)
        let ws = Workspace(vault: vault, home: false)
        let text = Page()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = text
        Self.windows.append(window)
        try await until(8) { text.ready }
        ws.attach(text)
        ws.replace(agent)
        ws.start()
        ws.open(note)
        try await until { text.text == Self.original }
        return (ws, text, note)
    }

    func settle(_ ws: Workspace) async throws {
        try await until(10) { !ws.busy }
        await ws.editor?.settled()
        try await Task.sleep(for: .milliseconds(50))
    }

    func keepingPrefs(_ body: () async throws -> Void) async rethrows {
        let saved = (Prefs.effort, Prefs.brainstormEffort, Prefs.prosePolish)
        Prefs.effort = .low
        Prefs.brainstormEffort = .high
        Prefs.prosePolish = false
        defer { (Prefs.effort, Prefs.brainstormEffort, Prefs.prosePolish) = saved }
        try await body()
    }

    @Test(.enabled(if: support != nil)) func aThreadKeepsFullMarkdownAndApplyLandsAsReviewableChanges() async throws {
        try await keepingPrefs {
            let agent = Planner([
                .init(chunks: [String(Self.plan.prefix(60)), String(Self.plan.dropFirst(60))]),
                .init(chunks: ["Beta first."]),
                .init(chunks: ["Added the plan."], edit: { $0 + "\n## Plan\n\nShip a beta on Tuesday.\n" }),
            ])
            let (ws, text, note) = try await setup(agent)
            defer { ws.quit() }
            ws.brainstorm("how should we launch?")
            try await settle(ws)
            #expect(ws.thread.map(\.role) == [.writer, .assistant])
            #expect(ws.thread.last?.text == Self.plan)
            #expect(ws.musing == nil && ws.phase == .idle)
            #expect(ws.review.isEmpty && text.text == Self.original)
            ws.brainstorm("which first?")
            try await settle(ws)
            #expect(ws.thread.count == 4)
            #expect(agent.efforts == [.high, .high])
            #expect(agent.newFiles == [true, true])
            #expect(agent.prompts[0].contains("planning partner") && !agent.prompts[0].contains("<conversation>"))
            #expect(agent.prompts[1].contains("<turn role=\"writer\">\nhow should we launch?\n</turn>"))
            #expect(agent.prompts[1].contains("<turn role=\"assistant\">\n## Plan"))
            #expect(Threads.load(note).map(\.text) == ws.thread.map(\.text))
            #expect(!Files.allowed(Threads.file(note).path))

            ws.applyBrainstorm(ws.thread[1].text)
            try await settle(ws)
            #expect(agent.prompts[2].contains("<idea>\n## Plan"))
            #expect(agent.efforts.last == .low)
            #expect(agent.prompts.count == 3)
            #expect(!ws.review.isEmpty)
            #expect(text.text.contains("Ship a beta on Tuesday."))
            ws.flushSave()
            #expect(try String(contentsOf: note, encoding: .utf8) == Self.original)
            ws.keep()
            ws.flushSave()
            #expect(try String(contentsOf: note, encoding: .utf8).contains("Ship a beta on Tuesday."))
            #expect(ws.thread.count == 4)

            let again = Workspace(vault: ws.vault, home: false)
            again.replace(Planner([]))
            defer { again.quit() }
            again.open(note)
            #expect(again.thread.map(\.text) == ws.thread.map(\.text))
            again.clearThread()
            #expect(again.thread.isEmpty && Threads.load(note).isEmpty)
        }
    }

    @Test(.enabled(if: support != nil)) func aReplyStreamsIntoTheThreadAndStopKeepsWhatArrived() async throws {
        try await keepingPrefs {
            let agent = Planner([.init(chunks: ["## Half\n\n- one"], holds: true)])
            let (ws, _, note) = try await setup(agent)
            defer { ws.quit() }
            ws.brainstormEffort = .low
            ws.brainstorm("think")
            try await until { ws.thread.last?.text == "## Half\n\n- one" }
            #expect(ws.busy && ws.musing == ws.thread.last?.id)
            #expect(ws.phase == .idle)
            #expect(agent.efforts == [.low])
            ws.cancelTurn()
            #expect(!ws.busy && ws.musing == nil)
            #expect(ws.thread.last?.text == "## Half\n\n- one")
            #expect(Threads.load(note).count == 2)
        }
    }

    @Test(.enabled(if: support != nil)) func aRenamedNoteKeepsItsThread() async throws {
        try await keepingPrefs {
            let (ws, _, note) = try await setup(Planner([.init(chunks: ["Yes."])]))
            defer { ws.quit() }
            ws.brainstorm("keep this")
            try await settle(ws)
            #expect(ws.rename(Note(url: note, modified: .now), to: "launch") == nil)
            #expect(ws.thread.map(\.text) == ["keep this", "Yes."])
            #expect(Threads.load(note).isEmpty)
        }
    }

    @Test(.enabled(if: support != nil)) func prosePolishIsOptIn() async throws {
        try await keepingPrefs {
            let slop: (String) -> String = { $0.replacingOccurrences(of: "We are building a tool", with: "We build more than a tool — not just an editor") }
            let agent = Planner([.init(edit: slop), .init(edit: slop), .init(edit: slop)])
            let (ws, text, _) = try await setup(agent)
            defer { ws.quit() }
            #expect(!ws.prosePolish)
            ws.ask("make it punchy")
            try await settle(ws)
            #expect(agent.prompts.count == 1)
            #expect(text.text.contains("not just an editor"))
            #expect(ws.review.hunks.contains { !$0.flags.isEmpty })
            ws.revert()
            try await until { text.text == Self.original }
            ws.prosePolish = true
            ws.effort = .high
            ws.ask("make it punchy")
            try await settle(ws)
            #expect(agent.prompts.count == 3)
            #expect(agent.prompts.last?.contains("did not apply your last edit") == true)
            #expect(agent.efforts == [.low, .high, .high])
            #expect(Prefs.prosePolish && Prefs.effort == .high)
        }
    }

    @Test(.enabled(if: support != nil)) func proposedFilesWaitForTheWriterAndStayInTheFolder() async throws {
        try await keepingPrefs {
            let agent = Planner([.init(chunks: ["Split it in two."], staged: [("Risks.md", "# Risks\n"), ("scratch.txt", "no")],
                                       proposed: [("plans/Rollout", "# Rollout\n"), ("../escape.md", "no")])])
            let (ws, _, note) = try await setup(agent, at: "work")
            defer { ws.quit() }
            ws.brainstorm("split the plan")
            try await settle(ws)
            #expect(Set(ws.proposals.map(\.relativePath)) == ["work/Risks.md", "work/plans/Rollout.md"])
            #expect(Set(ws.thread.last?.proposedFiles.map(\.relativePath) ?? []) == ["work/Risks.md", "work/plans/Rollout.md"])
            let rollout = ws.vault.appending(path: "work/plans/Rollout.md"), risks = ws.vault.appending(path: "work/Risks.md")
            #expect(!FileManager.default.fileExists(atPath: rollout.path) && !FileManager.default.fileExists(atPath: risks.path))

            #expect(ws.create(try #require(ws.proposals.first { $0.relativePath == "work/plans/Rollout.md" })))
            #expect(try String(contentsOf: rollout, encoding: .utf8) == "# Rollout\n")
            #expect(ws.notes.contains { $0.title == "Rollout" })
            #expect(ws.current == note)
            ws.dismiss(try #require(ws.proposals.first))
            #expect(ws.proposals.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: risks.path))

            let outside = FileManager.default.temporaryDirectory.appending(path: "quill-outside-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: ws.vault.appending(path: "door"), withDestinationURL: outside)
            for path in ["../escape.md", "/tmp/escape.md", ".hidden/a.md", "door/a.md", "door/deeper/a.md", "run.sh"] {
                #expect(!ws.create(ProposedFile(relativePath: path, content: "no")), "\(path)")
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path).isEmpty)
            #expect(!ws.create(ProposedFile(relativePath: "work/pitch.md", content: "gone")))
            #expect(try String(contentsOf: note, encoding: .utf8) == Self.original)
            #expect(try FileManager.default.contentsOfDirectory(atPath: ws.vault.appending(path: "work").path).sorted() == ["pitch.md", "plans"])
        }
    }

    @Test(.enabled(if: support != nil)) func aDirectRequestCanProposeAFileToo() async throws {
        try await keepingPrefs {
            let agent = Planner([.init(chunks: [""], staged: [("Next.md", "# Next\n")])])
            let (ws, _, _) = try await setup(agent)
            defer { ws.quit() }
            ws.ask("write the next steps into their own file")
            try await settle(ws)
            #expect(agent.newFiles == [true])
            #expect(ws.proposals.map(\.relativePath) == ["Next.md"])
            #expect(ws.phase == .said("1 new file to review."))
        }
    }

    @Test(.enabled(if: support != nil)) func pinnedPathsTravelWithEveryRequest() async throws {
        try await keepingPrefs {
            let agent = Planner([.init(), .init()])
            let (ws, _, _) = try await setup(agent)
            defer { ws.quit() }
            let outside = FileManager.default.temporaryDirectory.appending(path: "quill-pin-\(UUID().uuidString)").standardizedFileURL
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            ws.pin([outside, outside])
            #expect(ws.pinned.map(\.path) == [outside.path])
            #expect(ws.reachable.map(\.path).contains(outside.path))
            ws.brainstorm("use the pin")
            try await settle(ws)
            ws.ask("use the pin")
            try await settle(ws)
            #expect(agent.prompts.allSatisfy { $0.contains("- \(outside.path)") })
            #expect(agent.readable.map(\.path).contains(outside.path))
            #expect(permits(kind: "read", paths: [outside.appending(path: "a.md").path], file: nil, readable: agent.readable))
            ws.unpin(try #require(ws.pinned.first))
            #expect(!ws.reachable.map(\.path).contains(outside.path))
        }
    }

    @Test(.enabled(if: support != nil)) func searchRanksTitlesFirstThenQuotesTheMatchingLine() async throws {
        let vault = FileManager.default.temporaryDirectory.appending(path: "quill-find-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: vault.appending(path: "deep"), withIntermediateDirectories: true)
        let files = [
            "Splits.md": "# Splits\n",
            "On splits.md": "# Other\n\nIt splits.\n",
            "deep/Design.md": "# Design\n\nNothing here.\n\n- Over a long review we agreed that the architecture **splits** into two halves, and the second half is the one that matters.\n",
            "Groceries.md": "# Groceries\n\n- eggs\n",
        ]
        for (i, name) in ["Splits.md", "On splits.md", "deep/Design.md", "Groceries.md"].enumerated() {
            try files[name]!.write(to: vault.appending(path: name), atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(i - 10) * 100)], ofItemAtPath: vault.appending(path: name).path)
        }
        let ws = Workspace(vault: vault, home: false)
        ws.replace(Planner([]))
        defer { ws.quit() }
        ws.refresh()
        ws.search("splits")
        #expect(ws.matches("splits").map(\.note.title) == ["Splits", "On splits"])
        try await until { ws.found?.query == "splits" }
        let hits = ws.matches("splits")
        #expect(hits.map(\.note.title) == ["Splits", "On splits", "Design"])
        #expect(hits.map { $0.snippet == nil } == [true, true, false])
        let snippet = try #require(hits.last?.snippet)
        #expect(snippet.hasPrefix("…") && snippet.hasSuffix("…") && snippet.contains("architecture splits into two"), "\(snippet)")
        #expect(snippet.count < 90)

        let reads = await ws.index.reads
        ws.search("eggs")
        try await until { ws.found?.query == "eggs" }
        #expect(ws.matches("eggs").map(\.snippet) == ["eggs"])
        let after = await ws.index.reads
        #expect(after - reads == 2, "title matches for “splits” were never read before")
        ws.search("EGGS")
        try await until { ws.found?.query == "EGGS" }
        #expect(await ws.index.reads == after)
        try "# Groceries\n\n- oat milk\n".write(to: vault.appending(path: "Groceries.md"), atomically: true, encoding: .utf8)
        ws.refresh()
        ws.search("oat milk")
        try await until { ws.found?.query == "oat milk" }
        #expect(ws.matches("oat milk").map(\.note.title) == ["Groceries"])
        #expect(await ws.index.reads == after + 1)
        ws.search("  ")
        #expect(ws.found == nil && ws.matches("  ").isEmpty)
    }

    static let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhWDCigAAAABJRU5ErkJggg=="

    func send(_ page: Page, _ kind: String, _ files: [(name: String, type: String, base64: String)]) async throws {
        let list = files.map { "['\($0.name)', '\($0.type)', '\($0.base64)']" }.joined(separator: ",")
        let event = kind == "paste"
            ? "new ClipboardEvent('paste', { clipboardData: data, bubbles: true, cancelable: true })"
            : "new DragEvent('drop', { dataTransfer: data, bubbles: true, cancelable: true, clientX: -1, clientY: -1 })"
        _ = try await page.evaluateJavaScript("""
            (() => {
              const data = new DataTransfer();
              for (const [name, type, base64] of [\(list)]) data.items.add(new File([Uint8Array.from(atob(base64), c => c.charCodeAt(0))], name, { type }));
              quill.view.contentDOM.dispatchEvent(\(event));
              return true;
            })()
            """)
    }

    @Test(.enabled(if: support != nil)) func aPastedImageIsSavedBesideTheNoteAndLinkedAtTheCaret() async throws {
        let (ws, text, note) = try await setup(Planner([]), at: "work")
        defer { ws.quit() }
        text.setSelectedRange(NSRange(location: text.buffer.length, length: 0))
        try await send(text, "paste", [("My Shot (1).png", "image/png", Self.png)])
        try await until { text.text.contains("![](assets/My-Shot-1.png)") }
        let assets = note.deletingLastPathComponent().appending(path: "assets")
        let saved = assets.appending(path: "My-Shot-1.png")
        #expect(try Data(contentsOf: saved) == Data(base64Encoded: Self.png))
        #expect(text.text == Self.original + "![](assets/My-Shot-1.png)")
        #expect(Files.allowed(saved.path))
        #expect(Embeds.payload("path:assets/My-Shot-1.png", from: note, root: ws.vault, notes: ws.notes)["kind"] as? String == "image")
        try await send(text, "paste", [("My Shot (1).png", "image/png", Self.png)])
        try await until { text.text.contains("![](assets/My-Shot-1-2.png)") }
        try await send(text, "paste", [("", "image/png", Self.png)])
        try await until { text.text.contains("![](assets/pasted-") }
        #expect(try FileManager.default.contentsOfDirectory(atPath: assets.path).count == 3)
        ws.flushSave()
        #expect(try String(contentsOf: note, encoding: .utf8) == text.text)
    }

    @Test(.enabled(if: support != nil)) func droppedFilesAreNeverSilentlyLost() async throws {
        let (ws, text, note) = try await setup(Planner([]))
        defer { ws.quit() }
        text.setSelectedRange(NSRange(location: text.buffer.length, length: 0))
        let encode = { (s: String) in Data(s.utf8).base64EncodedString() }
        try await send(text, "drop", [("Brief [v2].md", "text/markdown", encode("# Brief\n")), ("list.txt", "text/plain", encode("eggs")), ("run.sh", "text/x-sh", encode("echo hi\n"))])
        try await until { text.text.contains("[[Brief v2]]") }
        #expect(try String(contentsOf: ws.vault.appending(path: "Brief v2.md"), encoding: .utf8) == "# Brief\n")
        #expect(text.text.contains("[[Brief v2]]\n\neggs"))
        ws.refresh()
        ws.take([Dropped(name: "pitch.md", mime: "text/markdown", text: try String(contentsOf: note, encoding: .utf8))])
        try await until { text.text.contains("[[pitch]]") }
        #expect(!FileManager.default.fileExists(atPath: ws.vault.appending(path: "pitch 2.md").path))
        ws.take([Dropped(name: "report.pdf", mime: "application/pdf")])
        #expect(ws.phase == .failed("Quill couldn't add report.pdf. Drop images, Markdown, or text files."))
        ws.take([Dropped(name: "x.png", mime: "image/png", data: "data:image/png;base64,@@@")])
        #expect(ws.phase == .failed("Quill couldn't add x.png. Drop images, Markdown, or text files."))
        ws.take([Dropped(name: "build.sh", mime: "text/x-sh", text: "echo ```\n")])
        try await until { text.text.contains("````sh\necho ```\n````") }
    }

    @Test(.enabled(if: support != nil)) func aLoneNoteServesTheImagesBesideIt() async throws {
        let saved = Files.roots
        defer { Files.roots = saved }
        let lone = FileManager.default.temporaryDirectory.appending(path: "quill-lone-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: lone, withIntermediateDirectories: true)
        try "# Lone\n".write(to: lone.appending(path: "lone.md"), atomically: true, encoding: .utf8)
        try Data(base64Encoded: Self.png)!.write(to: lone.appending(path: "shot.png"))
        let (ws, _, _) = try await setup(Planner([]))
        defer { ws.quit() }
        #expect(!Files.allowed(lone.appending(path: "shot.png").path))
        ws.open(lone.appending(path: "lone.md"))
        #expect(Files.allowed(lone.appending(path: "shot.png").path))
    }

    @Test func theLedgerStaysPrivateAndLibraryStaysShut() {
        let saved = Files.roots
        defer { Files.roots = saved }
        Files.roots = []
        #expect(!Files.allowed(Ledger.turns.path))
        #expect(!Files.allowed(Ledger.events.path))
        #expect(!Files.allowed(Ledger.dir.appending(path: "desk/a/pitch.md").path))
        #expect(!Files.allowed(Ledger.dir.appending(path: "Practice-other/a.md").path))
        #expect(Files.allowed(Ledger.dir.appending(path: "Practice/Your first edit.md").path))
        #expect(Files.allowed(Ledger.dir.appending(path: "Practice/assets/a.png").path))
        for library in ["Library", "library", "LIBRARY"] {
            #expect(!browsable("\(NSHomeDirectory())/\(library)/Keychains/x"), "\(library)")
            #expect(!permits(kind: "read", paths: ["\(NSHomeDirectory())/\(library)/Keychains/x"], file: nil, readable: []))
        }
        #expect(browsable("\(NSHomeDirectory())/honey/library/x.md"))
    }

    @Test(.enabled(if: support != nil)) func theDrawerStartsShutAndTheShortcutTogglesIt() async throws {
        let desk = Desk(root: try Snapshots.vault(), home: false, cascadeFrom: nil) { _ in }
        desk.ws.replace(Planner([]))
        defer { desk.ws.quit(); desk.window.close() }
        #expect(desk.drawer.isCollapsed && !desk.editor.chrome.brainstorm)
        desk.editor.chrome.brainstorm = true
        try await until { !desk.drawer.isCollapsed }
        desk.drawer.isCollapsed = true
        try await until { !desk.editor.chrome.brainstorm }
        let item = try #require(ShellTests.items(AppDelegate().menu()).first { $0.title == "Brainstorm" })
        #expect(item.keyEquivalent == "b" && item.keyEquivalentModifierMask == [.command, .shift])
    }

    @Test(.enabled(if: support != nil)) func thePageHidesWhenNoNoteIsOpen() async throws {
        let editor = EditorController(ws: Workspace(vault: try Snapshots.vault(), home: false))
        editor.ws.replace(Planner([]))
        let w = ShellTests.desk(editor)
        defer { editor.ws.quit(); w.close() }
        try await until { editor.text.isHidden }
        editor.ws.refresh()
        editor.ws.open(try #require(editor.ws.notes.first).url)
        try await until { !editor.text.isHidden }
        editor.ws.trash(Note(url: try #require(editor.ws.current), modified: .now))
        editor.ws.current = nil
        try await until { editor.text.isHidden }
    }

    @Test(.enabled(if: support != nil)) func thinkingSettingsReachEveryWindow() async throws {
        try await keepingPrefs {
            let home = Desk(root: try Snapshots.vault(), home: true, cascadeFrom: nil) { _ in }
            let other = Desk(root: try Snapshots.vault(), home: false, cascadeFrom: nil) { _ in }
            defer { home.window.close(); other.window.close() }
            for desk in [home, other] { AppDelegate.follow(desk) { [home, other] } }
            home.ws.effort = .high
            home.ws.brainstormEffort = .low
            home.ws.prosePolish = true
            try await until { other.ws.effort == .high && other.ws.brainstormEffort == .low && other.ws.prosePolish }
            other.ws.prosePolish = false
            try await until { !home.ws.prosePolish }
            try await Task.sleep(for: .milliseconds(100))
            #expect(!Prefs.prosePolish && !other.ws.prosePolish)
        }
    }

    @Test(.enabled(if: support != nil)) func brainstormKeepsMarginNotesAndANewNoteStartsWithAnEmptyThread() async throws {
        try await keepingPrefs {
            let (ws, _, _) = try await setup(Planner([.init(chunks: ["Fine."])]))
            defer { ws.quit() }
            ws.margin = [MarginNote(id: 3, range: NSRange(location: 2, length: 5), quote: "Lumen", note: "Name it later.")]
            ws.brainstorm("anything?")
            try await settle(ws)
            #expect(ws.margin.map(\.id) == [3])
            let stale = ws.vault.appending(path: "fresh.md")
            Threads.save([BrainstormMessage(role: .writer, text: "about a note that is gone")], for: stale)
            ws.follow("fresh")
            #expect(ws.current?.lastPathComponent == "fresh.md")
            #expect(ws.thread.isEmpty && Threads.load(stale).isEmpty)
        }
    }
}
