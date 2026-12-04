import AppKit
import QuillCore
import Testing
@testable import Quill

@MainActor
struct PageTests {
    static let sample = """
    ## How was my day?

    Okay. The hackathon ran long, but we placed **second** and the *pasta* was good.

    ## All I did

    - launched [Strobe](https://strobe.app)
    - ran the agent on riff, the perry ad, and printlight
      - the ad still needs a voiceover

    ## Tomorrow

    - [ ] call Sam about the cut
    - [x] send the draft

    > We build a tool that helps people write better.

    ```swift
    let quill = Page()
    ```

    See [[Voice]] for the rules.

    1. first
    2. second
    """

    static let bench = """
        ((n = 300) => {
          const view = quill.view;
          let at = view.state.selection.main.head;
          const times = [];
          const start = at;
          const begin = performance.now();
          for (let i = 0; i < n; i++) {
            const t = performance.now();
            view.dispatch({ changes: { from: at, insert: i % 7 === 6 ? ' ' : 'a' }, selection: { anchor: at + 1 }, userEvent: 'input.type' });
            at += 1;
            view.contentDOM.getBoundingClientRect();
            times.push(performance.now() - t);
          }
          const mean = (performance.now() - begin) / n;
          view.dispatch({ changes: { from: start, to: at }, selection: { anchor: start } });
          times.sort((a, b) => a - b);
          return JSON.stringify({ mean: Math.round(mean * 1000) / 1000, p50: times[Math.floor(n / 2)], p95: times[Math.floor(n * 0.95)], max: times[n - 1] });
        })()
        """

    static let listen = """
        (() => {
          const handler = window.webkit.messageHandlers.quill;
          const real = handler.postMessage.bind(handler);
          window.seen = [];
          handler.postMessage = (m) => { seen.push(m); real(m); };
          return true;
        })()
        """

    func holds(_ page: Page, _ script: String) async throws {
        try await until { (try? await page.evaluateJavaScript(script) as? Bool) == true }
        #expect(try await js(page, script) as? Bool == true, "\(script)")
    }

    func page(_ text: String = sample, dark: Bool = false, face: String = "sans") async throws -> (Page, NSWindow) {
        try await openPage(text, dark: dark, face: face)
    }

    func js(_ page: Page, _ script: String) async throws -> Any? {
        try await page.evaluateJavaScript(script)
    }

    func agent(_ page: Page, _ phrase: String, _ replacement: String, turn: Int = 1) async throws {
        let r = page.buffer.range(of: phrase)
        page.play([Change(range: r, text: replacement)], as: .agent(turn: turn, flags: []), turn: turn)
        try await until { !page.isPlaying }
        try await Task.sleep(for: .milliseconds(50))
    }

    @Test func typingInThePageKeepsTheNativeMirrorInStep() async throws {
        let (page, window) = try await page()
        defer { window.close() }
        _ = try await js(page, "quill.view.dispatch({changes: {from: 3, insert: 'So, '}, selection: {anchor: 7}})")
        _ = try await js(page, "quill.view.dispatch({changes: {from: quill.view.state.doc.length - 6, to: quill.view.state.doc.length, insert: 'last'}})")
        try await Task.sleep(for: .milliseconds(80))
        #expect(try await js(page, "quill.text()") as? String == page.text)
        #expect(page.text.hasPrefix("## So, How was my day?"))
        #expect(page.selectedRange().location == 7)
    }

    @Test func bracketShortcutsReachTheMenuInsteadOfIndenting() async throws {
        let (page, window) = try await page()
        defer { window.close() }
        let before = page.text
        for key in ["]", "["] {
            let prevented = try await js(page, "(() => { const e = new KeyboardEvent('keydown', {key: '\(key)', code: 'Bracket\(key == "]" ? "Right" : "Left")', metaKey: true, bubbles: true, cancelable: true}); quill.view.contentDOM.dispatchEvent(e); return e.defaultPrevented })()") as? Bool
            #expect(prevented == false)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(page.text == before)
    }

    @Test func anAgentEditPlaysInAndUndoesAsOneTurn() async throws {
        let (page, window) = try await page()
        defer { window.close() }
        var resolved: [(Int, Outcome)] = []
        page.onResolve = { hunks, outcome in resolved += hunks.map { ($0.id, outcome) } }
        try await agent(page, "ran long", "ran late")
        try await agent(page, "was good", "was great")
        #expect(page.text.contains("ran late") && page.text.contains("was great"))
        #expect(page.review.hunks.count == 2)
        #expect(try await js(page, "quill.text()") as? String == page.text)
        page.undo(nil)
        try await until { page.review.isEmpty }
        #expect(page.text == Self.sample)
        #expect(resolved.filter { $0.1 == .undone }.count == 2)
        page.redo(nil)
        try await until { page.review.hunks.count == 2 }
        #expect(page.text.contains("ran late") && page.text.contains("was great"))
    }

    @Test func keepAndRevertResolveHunksAndUndoBringsThemBack() async throws {
        let (page, window) = try await page()
        defer { window.close() }
        try await agent(page, "ran long", "ran late")
        try await agent(page, "was good", "was great", turn: 2)
        let word = page.buffer.range(of: "late")
        let late = try #require(page.review.hunks.first { NSIntersectionRange($0.range, word).length > 0 })
        page.keep([late])
        #expect(page.review.hunks.count == 1)
        let great = try #require(page.review.hunks.first)
        page.revert([great])
        try await until { page.text.contains("was good") }
        #expect(page.review.isEmpty)
        #expect(page.text.contains("ran late"))
        page.undo(nil)
        try await until { page.text.contains("was great") }
        #expect(page.review.hunks.count == 1)
        page.undo(nil)
        try await until { page.review.hunks.count == 2 }
        #expect(try await js(page, "quill.text()") as? String == page.text)
    }

    @Test func typingInsideAHunkMarksItTouchedAndAcrossItResolvesIt() async throws {
        let (page, window) = try await page()
        defer { window.close() }
        var rewritten = 0
        page.onResolve = { hunks, outcome in if outcome == .rewritten { rewritten += hunks.count } }
        try await agent(page, "ran long", "ran late")
        let hunk = try #require(page.review.hunks.first)
        try await type(page, "x", at: hunk.range.location + 1)
        #expect(page.review.hunks.first?.touched == true)
        let span = NSRange(location: hunk.range.location - 2, length: hunk.range.length + 4)
        _ = try await js(page, "quill.view.dispatch({changes: {from: \(span.location), to: \(NSMaxRange(span)), insert: 'Q'}, userEvent: 'input.type'})")
        try await until { page.review.isEmpty }
        #expect(rewritten == 1)
        #expect(try await js(page, "quill.text()") as? String == page.text)
    }

    @Test func swiftEditsMapThroughTypingStillInFlight() async throws {
        let (page, window) = try await page("alpha beta gamma")
        defer { window.close() }
        let base = page.version
        _ = try await js(page, "quill.view.dispatch({changes: {from: 0, insert: 'X '}}); quill.apply([[6, 10, 'BETA']], \(base), null)")
        try await until { page.text.contains("BETA") }
        #expect(page.text == "X alpha BETA gamma")
        #expect(try await js(page, "quill.text()") as? String == page.text)
    }

    @Test func anHTMLBlockFiltersChildrenOfTagsItUnwraps() async throws {
        let note = "# Page\n\n<div><main><img src=\"https://quill.invalid/a.png\" data-probe=\"1\" style=\"color:red\"><iframe src=\"https://quill.invalid/\"></iframe></main></div>\n\nAfter.\n"
        let (page, window) = try await page(note)
        defer { window.close() }
        try await until { (try? await page.evaluateJavaScript("!!document.querySelector('.cm-html img')") as? Bool) == true }
        let result = try await js(page, """
            (() => {
              const kept = new Set(['href', 'src', 'alt', 'title', 'width', 'height', 'colspan', 'rowspan', 'open', 'controls']);
              const extra = [];
              for (const el of document.querySelectorAll('.cm-html *')) for (const a of el.attributes) if (!kept.has(a.name)) extra.push(el.tagName + ' ' + a.name);
              return JSON.stringify({ extra, frame: !!document.querySelector('.cm-html iframe'), main: !!document.querySelector('.cm-html main') });
            })()
            """) as? String
        #expect(result == "{\"extra\":[],\"frame\":false,\"main\":false}", "\(result ?? "")")
    }

    @Test func typingCostsLessThanAFrame() async throws {
        let (page, window) = try await page()
        defer { window.close() }
        let result = try await js(page, Self.bench) as? String
        print("[page bench] \(result ?? "nil")")
        let times = try JSONDecoder().decode([String: Double].self, from: try #require(result?.data(using: .utf8)))
        #expect(times["p50"]! < 8)
    }

    static let planning = """
    # **Plan** for `v2` [[Voice|the voice]]

    Intro paragraph.

    | Task | Owner | Done |
    |:-----|:-----:|-----:|
    | **Draft** the *brief* | [[People/Sam\\|Sam]] | `no` |
    | [site](https://example.com) \\| copy |  | <img src=x onerror=alert(1)> |

    ## Code

    ```swift
    let page = "Quill"
    ```

    - item
    """

    @Test func aTableDrawsOutsideTheCaretAndOpensOnClick() async throws {
        let (page, window) = try await page(Self.planning)
        defer { window.close() }
        try await holds(page, "!!document.querySelector('.cm-table table')")
        let shape = try await js(page, """
            JSON.stringify({
              rows: document.querySelectorAll('.cm-table tr').length,
              cells: [...document.querySelectorAll('.cm-table tbody tr')].map((r) => r.children.length),
              strong: document.querySelector('.cm-table strong')?.textContent,
              em: document.querySelector('.cm-table em')?.textContent,
              code: document.querySelector('.cm-table code')?.textContent,
              link: document.querySelector('.cm-table-link')?.dataset.url,
              wiki: document.querySelector('.cm-table .cm-wikilink')?.dataset.note,
              pipe: document.querySelector('.cm-table tbody tr:nth-child(2) td').textContent,
              images: document.querySelectorAll('.cm-table img').length,
              align: document.querySelector('.cm-table th:nth-child(2)').style.textAlign
            })
            """) as? String
        #expect(shape == #"{"rows":3,"cells":[3,3],"strong":"Draft","em":"brief","code":"no","link":"https://example.com","wiki":"People/Sam","pipe":"site | copy","images":0,"align":"center"}"#, "\(shape ?? "")")
        _ = try await js(page, "(() => { const cell = document.querySelector('.cm-table tbody td'); cell.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, cancelable: true, button: 0 })) })()")
        try await holds(page, "!document.querySelector('.cm-table') && document.querySelectorAll('.cm-table-source').length === 4")
        let at = page.buffer.range(of: "**Draft**").location
        try await until { page.selectedRange().location == at }
        #expect(page.selectedRange().location == at)
        page.setSelectedRange(NSRange(location: page.buffer.range(of: "Intro").location, length: 0))
        try await holds(page, "!!document.querySelector('.cm-table table')")
        page.setSelectedRange(NSRange(location: page.buffer.range(of: "| Task").location - 1, length: 0))
        _ = try await js(page, "quill.view.contentDOM.dispatchEvent(new KeyboardEvent('keydown', { key: 'ArrowDown', code: 'ArrowDown', keyCode: 40, bubbles: true, cancelable: true }))")
        try await holds(page, "!document.querySelector('.cm-table')")
    }

    @Test func codeBlocksAreHighlightedAndOutlineTitlesDropMarkup() async throws {
        let (page, window) = try await page(Self.planning)
        defer { window.close() }
        try await holds(page, "[...document.querySelectorAll('.cm-fenced-code-line .cm-code-keyword')].some((e) => e.textContent === 'let')")
        try await holds(page, "!!document.querySelector('.cm-fenced-code-line .cm-code-string')")
        try await holds(page, "document.querySelector('.cm-rail-row')?.textContent === 'Plan for v2 the voice'")
    }

    @Test func tabIndentsInsideListsAndOtherwiseLeavesTheEditor() async throws {
        let (page, window) = try await page(Self.planning)
        defer { window.close() }
        let tab = "(() => { const e = new KeyboardEvent('keydown', { key: 'Tab', code: 'Tab', keyCode: 9, bubbles: true, cancelable: true }); quill.view.contentDOM.dispatchEvent(e); return e.defaultPrevented })()"
        page.setSelectedRange(NSRange(location: page.buffer.range(of: "Intro").location + 2, length: 0))
        #expect(try await js(page, tab) as? Bool == false)
        page.setSelectedRange(NSRange(location: NSMaxRange(page.buffer.range(of: "- item")), length: 0))
        #expect(try await js(page, tab) as? Bool == true)
        try await until { page.text.contains("  - item") }
        #expect(page.text.contains("  - item"))
    }

    @Test func findKeepsReplaceOpenAndCountsMatches() async throws {
        let (page, window) = try await page("tool one\n\ntool two\n\ntool three\n")
        defer { window.close() }
        page.setSelectedRange(NSRange(location: 0, length: 4))
        page.find(.selection)
        page.find(.replace)
        try await holds(page, "document.querySelector('.cm-search-count')?.textContent === '1 of 3'")
        page.find(.next)
        try await holds(page, "document.querySelector('.cm-search-count')?.textContent === '2 of 3'")
        page.find(.previous)
        try await holds(page, "document.documentElement.dataset.find === 'replace'")
        _ = try await js(page, "(() => { const i = document.querySelector('.cm-search [name=search]'); i.value = 'absent'; i.dispatchEvent(new Event('change', { bubbles: true })) })()")
        try await holds(page, "document.querySelector('.cm-search-count').textContent === 'No matches'")
        page.find(.show)
        try await holds(page, "document.documentElement.dataset.find === 'find'")
    }

    @Test func pastedAndDroppedFilesReachTheShellAndInsertLandsAtTheCaret() async throws {
        let (page, window) = try await page("before after")
        defer { window.close() }
        _ = try await js(page, Self.listen)
        _ = try await js(page, """
            (() => {
              const data = new DataTransfer();
              data.items.add(new File([new Uint8Array([137, 80, 78, 71])], 'shot.png', { type: 'image/png' }));
              const paste = new ClipboardEvent('paste', { bubbles: true, cancelable: true });
              Object.defineProperty(paste, 'clipboardData', { value: data });
              quill.view.contentDOM.dispatchEvent(paste);
              const files = new DataTransfer();
              files.items.add(new File(['# Hi'], 'note.md', { type: 'text/markdown' }));
              const drop = new DragEvent('drop', { bubbles: true, cancelable: true });
              Object.defineProperty(drop, 'dataTransfer', { value: files });
              quill.view.contentDOM.dispatchEvent(drop);
              return true;
            })()
            """)
        try await holds(page, "seen.some((m) => m.type === 'pasteImage' && m.mime === 'image/png' && m.name === 'shot.png' && m.data === 'data:image/png;base64,iVBORw==')")
        try await holds(page, "seen.some((m) => m.type === 'dropFiles' && m.files[0].name === 'note.md' && m.files[0].text === '# Hi')")
        #expect(page.text == "before after")
        _ = try await js(page, "quill.view.dispatch({ selection: { anchor: 7 } }); quill.insert('![](assets/shot.png) ')")
        try await until { page.text == "before ![](assets/shot.png) after" }
        #expect(page.text == "before ![](assets/shot.png) after")
        #expect(page.selectedRange().location == 28)
    }

    @Test func oldBasesAndAShrunkenSweepStayInBounds() async throws {
        let (page, window) = try await page()
        defer { window.close() }
        _ = try await js(page, Self.listen)
        _ = try await js(page, "quill.sweep()")
        _ = try await js(page, "(() => { for (let i = 0; i < 1500; i++) quill.view.dispatch({ changes: { from: 0, insert: 'x' } }) })()")
        _ = try await js(page, "quill.select(0, 0, 1499); quill.reveal(3, 0); quill.apply([[2, 4, 'yy']], 0, null)")
        _ = try await js(page, "quill.view.dispatch({ changes: { from: 0, to: quill.view.state.doc.length, insert: 'short' } })")
        try await Task.sleep(for: .milliseconds(2000))
        #expect(try await js(page, "seen.filter((m) => m.type === 'error').length") as? Int == 0)
        try await until { page.text == "short" }
        #expect(try await js(page, "quill.text()") as? String == page.text)
        _ = try await js(page, "quill.present(null, 0, 0)")
    }

    @Test(.enabled(if: Snapshots.dir != nil))
    func rendersPlanningBasics() async throws {
        for dark in [false, true] {
            let (page, window) = try await page(Self.planning + "\n- [x] done\n\n%%hidden%%\n", dark: dark)
            page.setSelectedRange(NSRange(location: page.buffer.range(of: "Intro").location, length: 0))
            page.find(.show)
            try await Task.sleep(for: .milliseconds(700))
            try await still(page)
            try await Task.sleep(for: .milliseconds(200))
            try await shoot(page, "\(Snapshots.dir!)/planning-\(dark ? "dark" : "light").png")
            window.close()
        }
    }

    @Test(.enabled(if: Snapshots.dir != nil))
    func rendersReviewNotesAndPresence() async throws {
        for face in ["sans", "serif"] {
            for dark in [false, true] {
                let (page, window) = try await page(dark: dark, face: face)
                try await agent(page, "ran long, but we placed", "ran past midnight, yet we placed")
                let hunk = try #require(page.review.hunks.first)
                page.focused = hunk.id
                page.card(hunk)
                let margin = notes(from: #"[{"quote": "We build a tool", "lens": "Clarity", "note": "Lead with who it is for."}]"#, in: page.text) ?? []
                page.notes(margin, active: nil, busy: false)
                page.present(page.paragraph(at: page.buffer.range(of: "launched").location))
                try await Task.sleep(for: .milliseconds(700))
                try await still(page)
                try await Task.sleep(for: .milliseconds(300))
                let image = try await page.takeSnapshot(configuration: nil)
                let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
                let url = URL(fileURLWithPath: Snapshots.dir!).appending(path: "page-\(face)-\(dark ? "dark" : "light").png")
                try rep.representation(using: .png, properties: [:])!.write(to: url)
                window.close()
            }
        }
    }
}
