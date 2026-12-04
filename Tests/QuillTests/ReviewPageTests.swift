import AppKit
import SwiftUI
import QuillCore
import Testing
@testable import Quill

@MainActor
@Suite(.serialized) struct ReviewPageTests {
    static let doc = """
    # Review

    The first paragraph says what the draft is for and runs long enough to wrap once or twice across the column.

    The second paragraph follows straight after the first, so a card dropped under the first line would cover it.

    The third paragraph closes the note with one more sentence that wraps across the column like real prose.
    """

    func js(_ page: Page, _ script: String) async throws -> Any? {
        try await page.evaluateJavaScript(script)
    }

    func agent(_ page: Page, _ phrase: String, _ replacement: String, turn: Int = 1) async throws {
        let r = page.buffer.range(of: phrase)
        page.play([Change(range: r, text: replacement)], as: .agent(turn: turn, flags: []), turn: turn)
        try await until { !page.isPlaying }
        try await Task.sleep(for: .milliseconds(50))
    }

    func head(_ page: Page) async throws -> Int {
        try await js(page, "quill.view.state.selection.main.head") as? Int ?? -1
    }

    static let overlap = """
        (() => {
          const card = document.querySelector('.cm-gloss');
          if (!card) return 'no card';
          const c = card.getBoundingClientRect();
          if (c.width === 0 || c.height === 0 || getComputedStyle(card).visibility === 'hidden') return 'hidden card';
          const hits = [...document.querySelectorAll('.cm-line')].filter((l) => {
            const r = l.getBoundingClientRect();
            return r.height > 0 && c.left < r.right && c.right > r.left && c.top < r.bottom && c.bottom > r.top;
          }).map((l) => l.textContent.slice(0, 30));
          return hits.length ? 'overlaps ' + hits.join(' | ') : 'clear';
        })()
        """

    @Test(arguments: [1030.0, 640.0, 1500.0, 420.0])
    func theOldWordsCardNeverCoversText(width: Double) async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        window.setContentSize(NSSize(width: width, height: 820))
        try await agent(page, "says what the draft is for", "names the reader")
        let hunk = try #require(page.review.hunks.first)
        page.focused = hunk.id
        page.card(hunk)
        try await Task.sleep(for: .milliseconds(150))
        try await still(page)
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await js(page, Self.overlap) as? String == "clear")
        #expect(try await js(page, Self.inside) as? String == "inside")
    }

    static let inside = """
        (() => {
          const s = quill.view.scrollDOM, edge = s.getBoundingClientRect().left + s.clientWidth;
          const out = [...document.querySelectorAll('.cm-content, .cm-line, .cm-gloss, .cm-note-card')]
            .filter((e) => !e.hidden && e.getBoundingClientRect().right > edge + 1).map((e) => e.className);
          return s.scrollWidth > s.clientWidth + 1 ? 'scrolls ' + s.scrollWidth + ' ' + out : out.length ? 'outside ' + out : 'inside';
        })()
        """

    static let apart = """
        (() => {
          const boxes = [...document.querySelectorAll('.cm-gloss, .cm-note-card')].filter((e) => !e.hidden).map((e) => e.getBoundingClientRect());
          if (boxes.length !== 3) return 'found ' + boxes.length;
          for (let i = 0; i < boxes.length; i++)
            for (let j = i + 1; j < boxes.length; j++) {
              const a = boxes[i], b = boxes[j];
              if (a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top) return 'overlap';
            }
          return 'apart';
        })()
        """

    @Test(arguments: [1100.0, 640.0, 420.0])
    func marginNotesStayOnScreenAndClearOfTheCard(width: Double) async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        window.setContentSize(NSSize(width: width, height: 900))
        try await agent(page, "says what the draft is for", "names the reader")
        let hunk = try #require(page.review.hunks.first)
        page.focused = hunk.id
        page.card(hunk)
        let margin = notes(from: #"[{"quote": "wrap once or twice", "lens": "Clarity", "note": "Say how many lines."}, {"quote": "The first paragraph", "lens": "Voice", "note": "Open on the reader."}]"#, in: page.text) ?? []
        page.notes(margin, active: nil, busy: false)
        try await Task.sleep(for: .milliseconds(500))
        try await still(page)
        try await Task.sleep(for: .milliseconds(300))
        try await until { (try? await js(page, Self.apart) as? String) == "apart" }
        #expect(try await js(page, Self.apart) as? String == "apart")
        #expect(try await js(page, Self.inside) as? String == "inside")
        if width < 1000 {
            #expect(try await js(page, Self.overlap) as? String == "clear")
            #expect(try await js(page, Self.overlap.replacingOccurrences(of: "'.cm-gloss'", with: "'.cm-note-card'")) as? String == "clear")
        }
        await Snapshots.render(page, "notes-\(Int(width))", dark: false)
        page.notes([], active: nil, busy: false)
        try await until { (try? await js(page, "document.querySelectorAll('.cm-note-room, .cm-note-card').length") as? Int) == 0 }
        #expect(try await js(page, "document.querySelectorAll('.cm-note-room').length") as? Int == 0)
    }

    @Test func theRailStaysClearOfTheChangeBarOnNarrowPages() async throws {
        let (page, window) = try await openPage("# One\n\nfirst words\n\n## Two\n\nsecond words")
        defer { window.close() }
        for width in [420.0, 640.0, 820.0, 1030.0] {
            window.setContentSize(NSSize(width: width, height: 700))
            if page.review.isEmpty { try await agent(page, "second words", "other words") }
            page.present(page.paragraph(at: page.buffer.range(of: "first").location))
            try await Task.sleep(for: .milliseconds(200))
            try await still(page)
            try await Task.sleep(for: .milliseconds(100))
            let gap = try await js(page, """
                (() => {
                  const ticks = Math.max(...[...document.querySelectorAll('.cm-rail-tick')].map((t) => t.getBoundingClientRect().right));
                  const line = document.querySelector('.cm-hunk-line');
                  const bar = line.getBoundingClientRect().left + parseFloat(getComputedStyle(line, '::after').left);
                  return Math.min(bar, document.querySelector('.cm-presence').getBoundingClientRect().left) - ticks;
                })()
                """) as? Double ?? -1
            #expect(gap >= 0, "width \(width) gap \(gap)")
        }
    }

    @Test func aCardForAnEditInsideATableSitsBelowTheWholeTable() async throws {
        let (page, window) = try await openPage("Intro.\n\n| Task | Owner |\n|---|---|\n| draft | Sam |\n| cut | Lee |\n\nAfter the table.\n")
        defer { window.close() }
        window.setContentSize(NSSize(width: 640, height: 800))
        try await agent(page, "draft", "outline")
        let hunk = try #require(page.review.hunks.first)
        page.focused = hunk.id
        page.card(hunk)
        try await Task.sleep(for: .milliseconds(200))
        try await still(page)
        try await Task.sleep(for: .milliseconds(200))
        let placed = """
            (() => {
              quill.view.measure();
              const card = document.querySelector('.cm-gloss:not([hidden])'), table = document.querySelector('.cm-table.cm-table-changed');
              if (!card || !table) return 'missing';
              const c = card.getBoundingClientRect(), t = table.getBoundingClientRect();
              const after = [...document.querySelectorAll('.cm-line')].find((l) => l.textContent.startsWith('After')).getBoundingClientRect();
              return c.top >= t.bottom - 1 && c.bottom <= after.top + 1 ? 'between' : [t.bottom, c.top, c.bottom, after.top].join();
            })()
            """
        try await until { (try? await js(page, placed) as? String) == "between" }
        #expect(try await js(page, placed) as? String == "between")
    }

    @Test func aSecondVersionAppearsOnACardAlreadyShown() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        try await agent(page, "says what the draft is for", "names the reader")
        let hunk = try #require(page.review.hunks.first)
        page.focused = hunk.id
        page.card(hunk)
        try await until { (try? await js(page, "quill.view.measure(), !!document.querySelector('.cm-gloss:not([hidden])')") as? Bool) == true }
        page.offer([(hunk.range, [Version(by: "Codex", text: "names the reader"), Version(by: "Claude Code", text: "says for whom")])])
        page.card(try #require(page.review.hunks.first))
        let names = "[...document.querySelectorAll('.cm-gloss-versions button')].map((b) => b.textContent).join()"
        try await until { (try? await js(page, names) as? String) == "Codex,Claude Code" }
        #expect(try await js(page, names) as? String == "Codex,Claude Code")
        #expect(try await js(page, "document.querySelectorAll('.cm-gloss').length") as? Int == 1)
    }

    @Test func aCardForAnUndrawnLineStaysHidden() async throws {
        let long = (1...600).map { "Paragraph \($0) of a long draft." }.joined(separator: "\n\n")
        let (page, window) = try await openPage(long)
        defer { window.close() }
        let at = page.buffer.range(of: "Paragraph 590 ").location
        _ = try await js(page, "quill.card({ id: 1, from: \(at), to: \(at + 9), old: 'x', flags: [], by: null, versions: [], shown: 0 }, 0); quill.notes([{ id: 2, from: \(at), to: \(at + 9), lens: null, note: 'n' }], null, false, 0)")
        let hidden = "quill.view.measure(), [...document.querySelectorAll('.cm-gloss, .cm-note-card')].map((e) => e.hidden).join()"
        try await still(page)
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await js(page, hidden) as? String == "true,true")
        page.reveal(NSRange(location: at, length: 9))
        try await until { (try? await js(page, hidden) as? String) == "false,false" }
        #expect(try await js(page, hidden) as? String == "false,false")
    }

    @Test func hoveringAChangeLeavesTheColumnWhereItIs() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        window.setContentSize(NSSize(width: 1030, height: 820))
        try await agent(page, "says what the draft is for", "names the reader")
        try await agent(page, "closes the note", "ends the note", turn: 2)
        try await still(page)
        let left = "quill.view.contentDOM.getBoundingClientRect().left"
        let before = try await js(page, left) as? Double
        for hunk in page.review.hunks {
            page.focused = hunk.id
            page.card(hunk)
            try await Task.sleep(for: .milliseconds(80))
            #expect(try await js(page, left) as? Double == before)
        }
        page.card(nil)
        try await Task.sleep(for: .milliseconds(80))
        #expect(try await js(page, left) as? Double == before)
    }

    @Test func decidingAChangeMovesToTheNextAndWraps() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        try await agent(page, "says what the draft is for", "names the reader")
        try await agent(page, "follows straight after", "comes right after")
        try await agent(page, "closes the note", "ends the note")
        let hunks = page.review.hunks.sorted { $0.range.location < $1.range.location }
        #expect(hunks.count == 3)
        page.setSelectedRange(NSRange(location: hunks[1].range.location + 1, length: 0))
        page.keep([hunks[1]])
        try await until { page.selectedRange().location == hunks[2].range.location }
        #expect(try await head(page) == hunks[2].range.location)
        page.revert([hunks[2]])
        try await until { page.selectedRange().location == hunks[0].range.location }
        #expect(try await head(page) == hunks[0].range.location)
        #expect(page.text.contains("closes the note"))
        page.revert([hunks[0]])
        try await until { page.text.contains("says what the draft is for") }
        #expect(page.review.isEmpty)
    }

    @Test func revertingAnEarlierChangeKeepsLaterRangesOnTheirWords() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        try await agent(page, "says what the draft is for", "names the reader")
        try await agent(page, "closes the note", "ends the note")
        let first = try #require(page.review.hunks.min { $0.range.location < $1.range.location })
        page.revert([first])
        try await until { page.text.contains("says what the draft is for") }
        let left = try #require(page.review.hunks.first)
        #expect(page.buffer.substring(with: left.range) == "ends the note")
        #expect(page.selectedRange().location == left.range.location)
    }

    @Test func focusFirstPutsTheCaretOnTheFirstChange() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        try await agent(page, "closes the note", "ends the note")
        try await agent(page, "says what the draft is for", "names the reader")
        page.setSelectedRange(NSRange(location: page.text.utf16.count, length: 0))
        page.focusFirst()
        let first = try #require(page.review.hunks.min { $0.range.location < $1.range.location })
        try await until { page.selectedRange().location == first.range.location }
        #expect(try await head(page) == first.range.location)
    }

    @Test func undoingTheNewerRequestReportsOnlyThatRequest() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        var undone: [Int] = []
        var undos: [Bool] = []
        page.onResolve = { hunks, outcome in if outcome == .undone { undone += hunks.map(\.id) } }
        page.onUndo = { _, back in undos.append(back) }
        try await agent(page, "says what the draft is for", "names the reader", turn: 1)
        try await agent(page, "closes the note", "ends the note", turn: 2)
        let second = try #require(page.review.turn(2).first)
        page.undo(nil)
        try await until { page.review.hunks.count == 1 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(undone == [second.id])
        #expect(undos == [true])
        #expect(page.review.turn(1).count == 1)
        #expect(try await js(page, "quill.text()") as? String == page.text)
    }

    @Test func aDeadContentProcessComesBackWithTheDraft() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        try await agent(page, "says what the draft is for", "names the reader")
        try await type(page, "Really. ", at: page.buffer.range(of: "The second").location)
        let caret = page.buffer.range(of: "third").location
        page.setSelectedRange(NSRange(location: caret, length: 0))
        try await until { (try? await head(page)) == caret }
        let text = page.text
        let pid = try #require(page.value(forKey: "_webProcessIdentifier") as? Int32)
        kill(pid, SIGKILL)
        try await until { !page.ready }
        try #require(!page.ready)
        try await until(8) { page.ready }
        try await until { (try? await js(page, "quill.text()") as? String) == text }
        #expect(page.text == text)
        #expect(page.review.hunks.count == 1)
        try await until { (try? await js(page, "document.querySelectorAll('.cm-hunk').length") as? Int) == 1 }
        #expect(try await head(page) == caret)
        try await type(page, "Still ", at: 0)
        #expect(try await js(page, "quill.text()") as? String == page.text)
    }

    @Test func thePageRefusesInlineScriptEvalAndFrames() async throws {
        let note = "# Page\n\n<div><iframe src=\"https://quill.invalid/\"></iframe><img src=\"https://quill.invalid/a.png\"></div>\n\nAfter.\n"
        let (page, window) = try await openPage(note)
        defer { window.close() }
        try await until { (try? await page.evaluateJavaScript("!!document.querySelector('.cm-html img')") as? Bool) == true }
        let result = try await js(page, """
            (() => {
              let ran = 'blocked';
              try { ran = String(eval('1 + 1')) } catch {}
              const s = document.createElement('script');
              s.textContent = 'window.inline = true';
              document.head.appendChild(s);
              return JSON.stringify({ eval: ran, inline: !!window.inline, frame: !!document.querySelector('.cm-html iframe') });
            })()
            """) as? String
        #expect(result == "{\"eval\":\"blocked\",\"inline\":false,\"frame\":false}")
    }

    static let blocks = """
    # Blocks

    ```mermaid
    flowchart LR
      A[Draft] --> B[Review]
    ```

    $$
    e^{i\\pi} + 1 = 0
    $$

    ![dot](dot.png)

    After.
    """

    @Test func diagramsMathAndImagesDrawUnderThePolicy() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "quill-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAEUlEQVR4nGOwzJiJFTEMLQkAlIpOgXjukpEAAAAASUVORK5CYII=")!.write(to: root.appending(path: "dot.png"))
        let note = root.appending(path: "blocks.md")
        Files.roots.insert(root.standardizedFileURL.path)
        let (page, window) = try await openPage("")
        defer { window.close() }
        page.onEmbed = { [weak page] target in page?.embeds([target: Embeds.payload(target, from: note, root: root, notes: [])]) }
        page.load(Self.blocks)
        let drawn = "JSON.stringify([!!document.querySelector('.cm-diagram svg'), !!document.querySelector('.cm-math-display .katex'), [...document.querySelectorAll('img')].some((i) => i.src.startsWith('quill-file:') && i.complete && i.naturalWidth > 0)])"
        try await until(8) { (try? await js(page, drawn) as? String) == "[true,true,true]" }
        #expect(try await js(page, drawn) as? String == "[true,true,true]")
        await Snapshots.render(page, "blocks-policy", dark: false)
    }

    @Test func findRunsFromSwift() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        let at = page.buffer.range(of: "paragraph").location
        page.setSelectedRange(NSRange(location: at, length: 9))
        page.find(.selection)
        page.find(.next)
        let second = page.buffer.range(of: "paragraph", range: NSRange(location: at + 1, length: page.buffer.length - at - 1)).location
        try await until { page.selectedRange() == NSRange(location: second, length: 9) }
        page.find(.previous)
        try await until { page.selectedRange() == NSRange(location: at, length: 9) }
        page.find(.show)
        try await until { (try? await js(page, "!!document.querySelector('.cm-search')") as? Bool) == true }
        #expect(try await js(page, "document.querySelector('.cm-search [name=search]').value") as? String == "paragraph")
        #expect(try await js(page, "getComputedStyle(document.querySelector('.cm-search [name=replace]')).display") as? String == "none")
        page.find(.replace)
        try await until { (try? await js(page, "getComputedStyle(document.querySelector('.cm-search [name=replace]')).display") as? String) != "none" }
    }

    @Test func theFindMenuReachesThePage() async throws {
        let (page, window) = try await openPage(Self.doc)
        defer { window.close() }
        let item = NSMenuItem(title: "Find and Replace…", action: #selector(NSTextView.performFindPanelAction(_:)), keyEquivalent: "")
        item.tag = 12
        #expect(page.validateUserInterfaceItem(item))
        #expect(NSApp.sendAction(item.action!, to: page, from: item))
        try await until { (try? await js(page, "getComputedStyle(document.querySelector('.cm-search [name=replace]')).display") as? String) ?? "none" != "none" }
    }
}

@MainActor
@Test func theCardMarksTheVersionOnThePage() async throws {
    Brand.register()
    let ws = Workspace(vault: try Snapshots.vault())
    let editor = EditorController(ws: ws)
    let w = Snapshots.window(NSSize(width: 1240, height: 820), dark: false)
    w.isReleasedWhenClosed = false
    defer { w.close() }
    w.contentViewController = editor
    ws.refresh()
    ws.open(try #require(ws.notes.first { $0.title == "pitch" }).url)
    try await until { editor.text.buffer.length > 0 }
    let hedge = editor.text.buffer.range(of: "We are basically trying to kind of build a tool that maybe helps people write better, in a way.")
    let lead = "We are building a tool that helps people write better."
    editor.text.play([Change(range: hedge, text: lead)], as: .agent(turn: 1, flags: [], by: "Codex"), turn: 1)
    await editor.text.settled()
    try await until(8) { !editor.text.isPlaying }
    editor.text.offer([(NSRange(location: hedge.location, length: lead.utf16.count), [Version(by: "Codex", text: lead), Version(by: "Claude Code", text: "We build a tool for better writing.")])])
    editor.text.setSelectedRange(NSRange(location: hedge.location + 4, length: 0))
    let active = "document.querySelector('.cm-gloss-versions [aria-pressed=true]')?.textContent ?? ''"
    try await until { (try? await editor.text.evaluateJavaScript(active) as? String) == "Codex" }
    editor.text.flip(try #require(editor.text.review.hunks.first).id, to: 1)
    try await until(8) { editor.text.text.contains("We build a tool for better writing.") && !editor.text.isPlaying }
    try await until { (try? await editor.text.evaluateJavaScript(active) as? String) == "Claude Code" }
}

@MainActor
struct EditorSnapshots {
    @Test(.enabled(if: Snapshots.dir != nil)) func reviewCardAtThreeWidths() async throws {
        Brand.register()
        for dark in [false, true] {
            for (name, width) in [("default", 1240.0), ("narrow", 860.0), ("wide", 1680.0)] {
                let ws = Workspace(vault: try Snapshots.vault())
                let editor = EditorController(ws: ws)
                let split = NSSplitViewController()
                let side = NSSplitViewItem(sidebarWithViewController: NSHostingController(rootView: Sidebar(ws: ws, chrome: editor.chrome)))
                side.minimumThickness = 210
                split.addSplitViewItem(side)
                split.addSplitViewItem(NSSplitViewItem(viewController: editor))
                NSApp.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let w = Snapshots.window(NSSize(width: width, height: 820), dark: dark)
                w.isReleasedWhenClosed = false
                w.contentViewController = split
                w.setContentSize(NSSize(width: width, height: 820))
                w.backgroundColor = Theme.paper
                ws.refresh()
                ws.open(try #require(ws.notes.first { $0.title == "pitch" }).url)
                editor.chrome.hinting = false
                try await Task.sleep(for: .milliseconds(300))
                let hedge = editor.text.buffer.range(of: "We are basically trying to kind of build a tool that maybe helps people write better, in a way.")
                try #require(hedge.location != NSNotFound)
                editor.text.play([Change(range: hedge, text: "We are building a tool that helps people write better.")], as: .agent(turn: 1, flags: [], by: "Codex"), turn: 1)
                await editor.text.settled()
                try await until(8) { !editor.text.isPlaying }
                editor.text.setSelectedRange(NSRange(location: hedge.location + 4, length: 0))
                try await Task.sleep(for: .milliseconds(200))
                try? await still(editor.text)
                try await Task.sleep(for: .milliseconds(450))
                await Snapshots.render(w.contentView!, "review-card-\(name)", dark: dark)
                if name == "default" {
                    editor.text.setSelectedRange(NSRange(location: 0, length: 0))
                    editor.text.find(.show)
                    try await Task.sleep(for: .milliseconds(200))
                    _ = try? await editor.text.evaluateJavaScript("const i = document.querySelector('.cm-search [name=search]'); i.value = 'tool'; i.dispatchEvent(new Event('input', { bubbles: true })); i.dispatchEvent(new KeyboardEvent('keyup', { bubbles: true }))")
                    try await Task.sleep(for: .milliseconds(450))
                    await Snapshots.render(w.contentView!, "find", dark: dark)
                    editor.text.find(.replace)
                    try await Task.sleep(for: .milliseconds(200))
                    await Snapshots.render(w.contentView!, "find-replace", dark: dark)
                }
                ws.revert()
                w.close()
            }
        }
    }
}
