import AppKit
import SwiftUI
import QuillCore

@MainActor
@Observable
final class Chrome {
    var commanding = false
    var draft = ""
    var hinting = !Prefs.spoke
    var selectedWords = 0
    var words = 0
    var marked = 0
    var coach: String?
    var history: [String] = Prefs.history
    var recall: Int?
    var stash = ""
    var searching = false
    var onboarding = false
    var option = false
    var brainstorm = false {
        didSet { if brainstorm != oldValue { drawer(brainstorm) } }
    }
    var composing = false
    var thought = ""
    var query = ""
    @ObservationIgnored var send: (Bool) -> Void = { _ in }
    @ObservationIgnored var drawer: (Bool) -> Void = { _ in }
    var talkKey = Prefs.talkKey {
        didSet { Prefs.talkKey = talkKey }
    }
    var face = Prefs.face {
        didSet { Prefs.face = face }
    }

    func remember(_ words: String) {
        history.removeAll { $0 == words }
        history.append(words)
        history = Array(history.suffix(30))
        recall = nil
        Prefs.history = history
    }
}

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--transcribe"), i + 1 < args.count {
            let file = URL(fileURLWithPath: args[i + 1])
            Task { @MainActor in
                let start = CFAbsoluteTimeGetCurrent()
                do {
                    let text = try await Listener().transcribe(file: file)
                    print(String(format: "%.2fs\t%@", CFAbsoluteTimeGetCurrent() - start, text))
                    exit(0)
                } catch {
                    print("error: \(error)")
                    exit(1)
                }
            }
            RunLoop.main.run()
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }

    private var desks: [Desk] = []
    private var settings: NSWindow?
    private var tabs: SettingsTabs?
    private weak var settingsSource: Desk?
    private var restoring = false

    private var desk: Desk {
        let key = NSApp.keyWindow ?? NSApp.mainWindow
        return desks.first { $0.window === key } ?? desks.first { $0.ws.home } ?? desks[0]
    }
    private var ws: Workspace { desk.ws }
    private var editor: EditorController { desk.editor }
    private var window: NSWindow { desk.window }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Brand.register()
        let env = ProcessInfo.processInfo.environment
        let vault = URL(fileURLWithPath: env["QUILL_VAULT"] ?? Prefs.vault ?? NSHomeDirectory() + "/Quill")
        let fresh = !FileManager.default.fileExists(atPath: vault.path)
        if fresh { seed(vault) }
        NSApp.mainMenu = menu()
        restoring = true
        let saved = Prefs.folders.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        let others = saved.filter { $0.standardizedFileURL.path != vault.standardizedFileURL.path }
        if saved.isEmpty || saved.count != others.count || env["QUILL_VAULT"] != nil { _ = open(root: vault, home: true) }
        for root in others { _ = open(root: root, home: false) }
        restoring = false
        remember()
        desk.editor.text.focus()
        NSApp.activate()
        if !Prefs.onboarded || ProcessInfo.processInfo.arguments.contains("--onboarding") { onboard() }
    }

    @discardableResult
    private func open(root: URL, home: Bool) -> Desk {
        let root = root.standardizedFileURL
        if let existing = desks.first(where: { $0.ws.vault.standardizedFileURL.path == root.path }) {
            existing.window.makeKeyAndOrderFront(nil)
            return existing
        }
        let made = Desk(root: root, home: home, cascadeFrom: desks.last?.window) { [weak self] in self?.show($0) }
        made.onClose = { [weak self] gone in
            guard let self else { return }
            self.desks.removeAll { $0 === gone }
            if self.settingsSource === gone {
                self.settings?.close()
                self.settings = nil
                self.tabs = nil
            }
            if !self.terminating { self.remember() }
            if self.desks.isEmpty { self.settings?.close() }
        }
        desks.append(made)
        Self.follow(made) { [weak self] in self?.desks ?? [] }
        made.window.makeKeyAndOrderFront(nil)
        made.ws.start()
        if !home { NSDocumentController.shared.noteNewRecentDocumentURL(root) }
        if !restoring { remember() }
        return made
    }

    private var terminating = false

    private func remember() {
        Prefs.folders = desks.map { $0.ws.vault.path }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { open(url) }
    }

    private func open(_ url: URL) {
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) else { return }
        if folder.boolValue {
            open(root: url, home: url.standardizedFileURL.path == Self.homeVault.path)
            return
        }
        let path = url.standardizedFileURL.path
        let owner = desks.filter { path.hasPrefix($0.ws.vault.standardizedFileURL.path + "/") }
            .max { $0.ws.vault.path.count < $1.ws.vault.path.count }
        let target = owner ?? Self.root(for: url).map { open(root: $0, home: false) } ?? open(root: Self.homeVault, home: true)
        target.window.makeKeyAndOrderFront(nil)
        target.ws.refreshLater()
        target.ws.open(url.standardizedFileURL)
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    static var homeVault: URL { URL(fileURLWithPath: Prefs.vault ?? NSHomeDirectory() + "/Quill").standardizedFileURL }

    static func root(for file: URL) -> URL? {
        let home = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL
        var dir = file.deletingLastPathComponent().standardizedFileURL
        let start = dir
        while dir.path.hasPrefix(home.path + "/") {
            if FileManager.default.fileExists(atPath: dir.appending(path: ".git").path) { return dir }
            dir = dir.deletingLastPathComponent()
        }
        let broad = start == home || start.deletingLastPathComponent() == home || start.path == "/" || !start.path.hasPrefix(home.path + "/")
        return broad ? nil : start
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag, desks.isEmpty {
            _ = open(root: Self.homeVault, home: true)
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        remember()
        terminating = true
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        for d in desks { d.ws.quit() }
    }

    private func seed(_ vault: URL) {
        try? FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let welcome = """
        # Welcome to Quill

        Quill is a quiet place to write, with a co-writer who listens. Your notes are plain Markdown files in a folder on your Mac, so they open anywhere.

        ## Try it

        Here is a pitch with a weak opening. Hold **\(Prefs.talkKey.label)**, your talk key, say *"make the first sentence confident and short"*, then let go. You can choose another talk key in Settings, under Shortcuts.

        > We are basically trying to kind of build a tool that maybe helps people write better, in a way.

        Writers lose hours to editing. Quill gives them an editor that listens, then shows its work: every change lands in front of you, tinted until you keep it or revert it.

        ## Good to know

        - Press ⌘K to type a request instead of speaking, or ⇧⌘K to talk without holding a key.
        - Select a passage first and "this" means that passage.
        - Put the caret in a change to see what it replaced. ⌘↩ keeps it, ⌘⌫ reverts it, ⌘] jumps to the next one.
        - One ⌘Z takes back a whole request.
        - Ask *"what do you think?"* and the co-writer leaves notes in the margin instead of editing. Say *"just notes"*, or press ⌥↩ when you type, to make sure.
        """
        try? welcome.write(to: vault.appending(path: "Welcome.md"), atomically: true, encoding: .utf8)
    }

    func menu() -> NSMenu {
        let bar = NSMenu()
        func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, target: AnyObject? = nil, tag: Int = 0) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            i.tag = tag
            return i
        }
        func item(_ title: String, _ action: Selector?, _ s: Shortcut, target: AnyObject? = nil) -> NSMenuItem {
            item(title, action, s.key, s.mods, target: target)
        }
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let top = NSMenuItem()
            top.submenu = m
            bar.addItem(top)
            return m
        }

        let services = NSMenu()
        NSApp.servicesMenu = services
        let servicesItem = item("Services", nil)
        servicesItem.submenu = services
        _ = add("Quill", [
            item("About Quill", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            .separator(),
            item("Settings…", #selector(openSettings), .settings, target: self),
            item("Install Command Line Tool…", #selector(installTool), target: self),
            .separator(),
            servicesItem,
            .separator(),
            item("Hide Quill", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Quill", #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = add("File", [
            item("New Note", #selector(newNote), .newNote, target: self),
            item("New Note in Folder…", #selector(newNoteInFolder), "n", [.command, .option], target: self),
            .separator(),
            item("Open…", #selector(openFolder), "o", target: self),
            recent(),
            item("Quick Open…", #selector(quickOpen), .quickOpen, target: self),
            .separator(),
            item("Save", #selector(save), "s", target: self),
            item("Rename…", #selector(rename), "", target: self),
            item("Show in Finder", #selector(reveal), "r", [.command, .option], target: self),
            .separator(),
            item("Move to Trash", #selector(trash), target: self),
            .separator(),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
        ])
        let findMenu = NSMenu(title: "Find")
        [
            item("Find…", #selector(EditorController.findInNote(_:)), .find),
            item("Find and Replace…", #selector(EditorController.replaceInNote(_:)), .replace),
            item("Find Next", #selector(EditorController.findNextInNote(_:)), "g"),
            item("Find Previous", #selector(EditorController.findPreviousInNote(_:)), "g", [.command, .shift]),
            item("Use Selection for Find", #selector(EditorController.findSelection(_:)), .findSelection),
            item("Jump to Selection", #selector(EditorController.revealSelection(_:)), "j"),
        ].forEach(findMenu.addItem)
        let spelling = NSMenu(title: "Spelling and Grammar")
        [
            item("Show Spelling and Grammar", #selector(NSText.showGuessPanel(_:)), ":"),
            item("Check Document Now", #selector(NSText.checkSpelling(_:)), ";"),
            .separator(),
            item("Check Spelling While Typing", #selector(NSTextView.toggleContinuousSpellChecking(_:))),
        ].forEach(spelling.addItem)
        let spellingItem = item("Spelling and Grammar", nil)
        spellingItem.submenu = spelling
        let findItem = item("Find", nil)
        findItem.submenu = findMenu
        _ = add("Edit", [
            item("Undo", Selector(("undo:")), .undo),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Paste and Match Style", #selector(NSTextView.pasteAsPlainText(_:)), "v", [.command, .option, .shift]),
            item("Delete", #selector(NSText.delete(_:))),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            findItem,
            spellingItem,
        ])
        _ = add("Format", [
            item("Bold", #selector(Page.bold(_:)), "b"),
            item("Italic", #selector(Page.italic(_:)), "i"),
            item("Strikethrough", #selector(Page.strike(_:)), "x", [.command, .shift]),
            item("Code", #selector(Page.code(_:)), "c", [.command, .option]),
            .separator(),
            item("Heading 1", #selector(Page.heading(_:)), "1", tag: 1),
            item("Heading 2", #selector(Page.heading(_:)), "2", tag: 2),
            item("Heading 3", #selector(Page.heading(_:)), "3", tag: 3),
            item("Body Text", #selector(Page.heading(_:)), tag: 0),
        ])
        let agents = NSMenu(title: "Choose Co-writer")
        for (i, spec) in AgentSpec.all.enumerated() {
            if spec.api, i > 0, !AgentSpec.all[i - 1].api { agents.addItem(.separator()) }
            agents.addItem(item(spec.name, #selector(chooseAgent(_:)), target: self, tag: i))
        }
        agents.addItem(.separator())
        agents.addItem(item("Co-writer Settings…", #selector(moreModels), target: self))
        let agentsItem = item("Choose Co-writer", nil)
        agentsItem.submenu = agents
        let models = NSMenu(title: "Model")
        models.delegate = self
        let modelsItem = item("Model", nil)
        modelsItem.submenu = models
        let hold = item("Hold to Talk", #selector(holdHint), target: self)
        _ = add("Co-writer", [
            item("Ask…", #selector(ask), .ask, target: self),
            item("Talk", #selector(toggleTalk), .talk, target: self),
            hold,
            item("Brainstorm", #selector(toggleBrainstorm), .brainstorm, target: self),
            item("Stop", #selector(stop), .stop, target: self),
            .separator(),
            item("Keep Change", #selector(keepChange), .keep, target: self),
            item("Revert Change", #selector(revertChange), .revert, target: self),
            item("Keep All Changes", #selector(keepAll), .keepAll, target: self),
            item("Revert All Changes", #selector(revertAll), .revertAll, target: self),
            item("Next Change", #selector(nextChange), .next, target: self),
            item("Previous Change", #selector(previousChange), .previous, target: self),
            .separator(),
            agentsItem,
            modelsItem,
        ])
        _ = add("View", [
            item("Hide Sidebar", #selector(NSSplitViewController.toggleSidebar(_:)), "s", [.command, .control]),
            .separator(),
            item("Actual Size", #selector(EditorController.actualSize(_:)), "0"),
            item("Zoom In", #selector(EditorController.zoomIn(_:)), "+"),
            {
                let i = item("Zoom In", #selector(EditorController.zoomIn(_:)), "=")
                i.isHidden = true
                i.allowsKeyEquivalentWhenHidden = true
                return i
            }(),
            item("Zoom Out", #selector(EditorController.zoomOut(_:)), "-"),
            .separator(),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control]),
        ])
        let windowMenu = add("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        NSApp.windowsMenu = windowMenu
        NSApp.helpMenu = add("Help", [
            item("Welcome to Quill", #selector(welcome), target: self),
            item("Show Onboarding", #selector(onboard), target: self),
        ])
        return bar
    }

    private func recent() -> NSMenuItem {
        let list = NSMenu(title: "Open Recent")
        list.perform(NSSelectorFromString("_setMenuName:"), with: "NSRecentDocumentsMenu")
        list.addItem(NSMenuItem(title: "Clear Menu", action: #selector(NSDocumentController.clearRecentDocuments(_:)), keyEquivalent: ""))
        let item = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        item.submenu = list
        return item
    }

    @objc private func newNote() {
        let here = ws.current?.deletingLastPathComponent()
        ws.create(in: here.flatMap { $0.path.hasPrefix(ws.vault.path) && FileManager.default.fileExists(atPath: $0.path) ? $0 : nil })
    }

    @objc private func newNoteInFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "New Note Here"
        panel.message = "Quill writes the note into this folder and reads the folder when you ask about it."
        panel.directoryURL = ws.current?.deletingLastPathComponent() ?? ws.vault
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK, let self, let folder = panel.url?.standardizedFileURL else { return }
            let path = folder.path
            let owner = self.desks.filter { path == $0.ws.vault.standardizedFileURL.path || path.hasPrefix($0.ws.vault.standardizedFileURL.path + "/") }
                .max { $0.ws.vault.path.count < $1.ws.vault.path.count }
            let target = owner ?? self.open(root: Self.root(for: folder.appending(path: "x.md")) ?? folder, home: false)
            target.window.makeKeyAndOrderFront(nil)
            target.ws.create(in: folder)
        }
    }

    @objc private func installTool() {
        guard let tool = Bundle.main.url(forResource: "quill", withExtension: nil, subdirectory: "bin") else {
            ws.fail("This build of Quill has no command line tool. Use the Quill in Applications.")
            return
        }
        let candidates = ["/usr/local/bin", NSHomeDirectory() + "/.local/bin"]
        let fm = FileManager.default
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let alert = NSAlert()
        for dir in candidates where fm.isWritableFile(atPath: dir) || (dir.hasPrefix(NSHomeDirectory()) && (try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)) != nil) {
            let link = dir + "/quill"
            try? fm.removeItem(atPath: link)
            guard (try? fm.createSymbolicLink(atPath: link, withDestinationPath: tool.path)) != nil else { continue }
            alert.messageText = "Installed quill in \(dir)"
            alert.informativeText = "Type quill . in a terminal to open that folder in Quill, or quill notes.md to open a note."
                + (path.split(separator: ":").contains(Substring(dir)) || dir == "/usr/local/bin" ? "" : " Add \(dir) to your PATH first.")
            alert.beginSheetModal(for: window)
            return
        }
        alert.messageText = "Couldn't install the command line tool"
        alert.informativeText = "Quill couldn't write to /usr/local/bin or ~/.local/bin."
        alert.beginSheetModal(for: window)
    }
    @objc private func ask() { editor.command() }
    @objc private func toggleTalk() { editor.toggleTalk() }
    @objc private func toggleBrainstorm() { editor.chrome.brainstorm.toggle() }
    @objc private func holdHint() {}
    @objc private func stop() { ws.cancelTurn() }
    @objc private func keepChange() { ws.focused.map { ws.keep([$0]) } }
    @objc private func revertChange() { ws.focused.map { ws.revert([$0]) } }
    @objc private func keepAll() { ws.keep() }
    @objc private func revertAll() { ws.revert() }
    @objc private func nextChange() { ws.step(true) }
    @objc private func previousChange() { ws.step(false) }
    @objc private func chooseModel(_ sender: NSMenuItem) { (sender.representedObject as? String).map(ws.choose(model:)) }
    @objc private func quickOpen() {
        if desk.sidebar.isCollapsed { desk.sidebar.animator().isCollapsed = false }
        editor.chrome.searching = true
    }
    @objc private func save() { ws.flushSave() }
    @objc private func chooseAgent(_ sender: NSMenuItem) { ws.agentID = AgentSpec.all[sender.tag].id }
    @objc private func reveal() {
        NSWorkspace.shared.activateFileViewerSelecting([ws.current ?? ws.vault])
    }

    @objc private func rename() {
        guard let note = ws.notes.first(where: { $0.url == ws.current }) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename note"
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: note.title)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] r in
            guard r == .alertFirstButtonReturn, let self, let problem = self.ws.rename(note, to: field.stringValue) else { return }
            self.ws.fail(problem)
        }
    }

    @objc private func trash() {
        guard let note = ws.notes.first(where: { $0.url == ws.current }) else { return }
        ws.trash(note)
    }

    @objc func onboard() {
        let desk = desks.first { $0.ws.home } ?? desk
        let ws = desk.ws, editor = desk.editor, window = desk.window
        guard let content = window.contentView, desk.overlay == nil else { return }
        Prefs.onboardStarted = Date.now.timeIntervalSince1970
        Ledger.event("onboarding-started")
        let run = Firstrunner(current: ws.vault)
        let host = NSHostingView(rootView: Onboarding(ws: ws, chrome: editor.chrome, run: run) { [weak self, weak desk] picked in
            if let desk { self?.landed(picked, in: desk) }
        })
        host.sizingOptions = []
        host.appearance = NSAppearance(named: .darkAqua)
        host.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            host.topAnchor.constraint(equalTo: content.topAnchor),
            host.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        desk.overlay = host
        editor.chrome.onboarding = true
        for accessory in window.titlebarAccessoryViewControllers { accessory.view.isHidden = true }
    }

    private func landed(_ picked: (sentence: String, source: String)?, in desk: Desk) {
        let ws = desk.ws, editor = desk.editor, window = desk.window
        let (sentence, source) = picked ?? ("We are basically trying to kind of build a tool that maybe helps people write better, in a way.", "a sample pitch")
        let practice = Ledger.dir.appending(path: "Practice")
        try? FileManager.default.createDirectory(at: practice, withIntermediateDirectories: true)
        let url = practice.appending(path: "Your first edit.md")
        try? "# Your first edit\n\nThis page lives outside your notes, so nothing here touches them.\n\n\(sentence)\n".write(to: url, atomically: true, encoding: .utf8)
        ws.open(url)
        let r = editor.text.buffer.range(of: sentence)
        if r.location != NSNotFound { editor.text.setSelectedRange(r) }
        editor.text.focus()
        editor.chrome.hinting = false
        editor.chrome.coach = source
        Prefs.onboarded = true
        editor.chrome.onboarding = false
        for accessory in window.titlebarAccessoryViewControllers { accessory.view.isHidden = false }
        Ledger.event("onboarding-finished")
        guard let overlay = desk.overlay else { return }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.15 : 0.7
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.77, 0, 0.175, 1)
            overlay.animator().alphaValue = 0
        }, completionHandler: {
            MainActor.assumeIsolated {
                overlay.removeFromSuperview()
                desk.overlay = nil
            }
        })
    }

    @objc private func welcome() {
        let home = desks.first { $0.ws.home } ?? open(root: Self.homeVault, home: true)
        let url = home.ws.vault.appending(path: "Welcome.md")
        if !FileManager.default.fileExists(atPath: url.path) {
            seed(home.ws.vault)
            home.ws.refresh()
        }
        home.window.makeKeyAndOrderFront(nil)
        home.ws.open(url)
    }

    @objc private func openFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.init(filenameExtension: "md")!, .folder]
        panel.allowsMultipleSelection = true
        panel.prompt = "Open"
        panel.message = "Open a folder to write notes in it, or open a note."
        panel.directoryURL = ws.vault.deletingLastPathComponent()
        panel.beginSheetModal(for: window) { [weak self] r in
            guard r == .OK else { return }
            self?.application(NSApp, open: panel.urls)
        }
    }

    @objc private func openSettings() { show(nil) }

    func show(_ pane: Pane?) {
        if settings == nil {
            let home = desks.first { $0.ws.home } ?? desk
            let tabs = SettingsTabs.make(home.ws, home.editor.chrome)
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable]
            w.toolbarStyle = .preference
            w.isReleasedWhenClosed = false
            w.setFrameAutosaveName("Settings")
            tabs.show(Prefs.pane.flatMap(Pane.init(rawValue:)) ?? .general)
            if !w.setFrameUsingName("Settings") { w.center() }
            settings = w
            self.tabs = tabs
            settingsSource = home
        }
        if let pane { tabs?.show(pane) }
        settings?.makeKeyAndOrderFront(nil)
    }

    static func follow(_ source: Desk, _ all: @escaping @MainActor @Sendable () -> [Desk]) {
        withObservationTracking {
            _ = (source.ws.agentID, source.ws.learn, source.ws.crew, source.editor.chrome.talkKey, source.editor.chrome.face)
            _ = (source.ws.effort, source.ws.brainstormEffort, source.ws.prosePolish)
        } onChange: { [weak source] in
            Task { @MainActor in
                guard let source else { return }
                spread(source, to: all())
                follow(source, all)
            }
        }
    }

    static func spread(_ source: Desk, to all: [Desk]) {
        let ws = source.ws, chrome = source.editor.chrome
        for d in all where d !== source {
            if d.ws.agentID != ws.agentID { d.ws.agentID = ws.agentID }
            if d.ws.learn != ws.learn { d.ws.learn = ws.learn }
            if d.ws.effort != ws.effort { d.ws.effort = ws.effort }
            if d.ws.brainstormEffort != ws.brainstormEffort { d.ws.brainstormEffort = ws.brainstormEffort }
            if d.ws.prosePolish != ws.prosePolish { d.ws.prosePolish = ws.prosePolish }
            for id in Set(d.ws.crew).symmetricDifference(ws.crew) { d.ws.toggle(mate: id) }
            if d.editor.chrome.talkKey != chrome.talkKey { d.editor.chrome.talkKey = chrome.talkKey }
            if d.editor.chrome.face != chrome.face { d.editor.chrome.face = chrome.face }
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !desks.isEmpty else { return false }
        switch item.action {
        case #selector(chooseAgent(_:)):
            let spec = AgentSpec.all[item.tag]
            item.state = ws.agentID == spec.id ? .on : .off
            item.image = Mark.image(spec, dark: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua)
        case #selector(stop):
            if case .idle = ws.phase { return ws.listener.isListening || ws.busy }
        case #selector(toggleBrainstorm):
            item.title = editor.chrome.brainstorm ? "Hide Brainstorm" : "Brainstorm"
            return !editor.chrome.onboarding
        case #selector(ask), #selector(toggleTalk), #selector(rename), #selector(trash), #selector(save):
            return ws.current != nil
        case #selector(holdHint):
            item.title = "Hold \(editor.chrome.talkKey.title) to Talk"
            return false
        case #selector(keepChange), #selector(revertChange):
            return ws.focused != nil
        case #selector(keepAll), #selector(revertAll), #selector(nextChange), #selector(previousChange):
            return !ws.review.isEmpty
        case #selector(chooseModel(_:)):
            item.state = ws.model?.id == item.representedObject as? String ? .on : .off
        default: break
        }
        return true
    }
}

extension AppDelegate: NSMenuItemValidation {}

@MainActor
final class Desk: NSObject, NSWindowDelegate {
    let ws: Workspace
    let editor: EditorController
    let window: NSWindow
    let sidebar: NSSplitViewItem
    let drawer: NSSplitViewItem
    private let brainstormButton = NSButton()
    private var collapse: NSKeyValueObservation?
    var overlay: NSView?
    var onClose: ((Desk) -> Void)?

    init(root: URL, home: Bool, cascadeFrom previous: NSWindow?, settings: @escaping (Pane?) -> Void) {
        ws = Workspace(vault: root, home: home)
        ws.showSettings = settings
        editor = EditorController(ws: ws)
        let split = NSSplitViewController()
        let side = NSSplitViewItem(sidebarWithViewController: NSHostingController(rootView: Sidebar(ws: ws, chrome: editor.chrome, settings: settings)))
        side.minimumThickness = 210
        side.maximumThickness = 320
        side.canCollapse = true
        sidebar = side
        split.addSplitViewItem(side)
        let main = NSSplitViewItem(viewController: editor)
        main.titlebarSeparatorStyle = .none
        main.minimumThickness = 360
        split.addSplitViewItem(main)
        let brainstorm = NSHostingController(rootView: BrainstormDrawer(ws: ws, chrome: editor.chrome))
        brainstorm.sizingOptions = []
        let panel = NSSplitViewItem(inspectorWithViewController: brainstorm)
        panel.minimumThickness = 320
        panel.maximumThickness = 480
        panel.canCollapse = true
        panel.isCollapsed = true
        panel.titlebarSeparatorStyle = .none
        drawer = panel
        split.addSplitViewItem(panel)
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 820),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.titlebarAppearsTransparent = true
        window.titleVisibility = home ? .hidden : .visible
        window.tabbingMode = .disallowed
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1240, height: 820))
        window.minSize = NSSize(width: 640, height: 420)
        let name = home ? "Quill" : "Quill " + Workspace.key(root)
        if !window.setFrameUsingName(name) {
            if let previous {
                window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: previous.frame.minX, y: previous.frame.maxY)))
            } else if let area = (window.screen ?? NSScreen.main)?.visibleFrame {
                window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
            }
        }
        window.setFrameAutosaveName(name)
        window.backgroundColor = Theme.paper
        let toggle = NSButton(image: NSImage(systemSymbolName: "sidebar.left", accessibilityDescription: "Toggle Sidebar")!,
                              target: nil, action: #selector(NSSplitViewController.toggleSidebar(_:)))
        toggle.bezelStyle = .accessoryBarAction
        toggle.isBordered = false
        toggle.contentTintColor = Theme.soft
        toggle.toolTip = "Toggle Sidebar (⌃⌘S)"
        toggle.frame = NSRect(x: 4, y: 0, width: 30, height: 28)
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: 38, height: 28))
        holder.addSubview(toggle)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = holder
        accessory.layoutAttribute = .left
        window.addTitlebarAccessoryViewController(accessory)
        brainstormButton.image = NSImage(systemSymbolName: "bubble.left.and.bubble.right", accessibilityDescription: "Brainstorm")
        brainstormButton.target = self
        brainstormButton.action = #selector(toggleBrainstorm)
        brainstormButton.bezelStyle = .accessoryBarAction
        brainstormButton.isBordered = false
        brainstormButton.contentTintColor = Theme.soft
        brainstormButton.toolTip = "Brainstorm (⇧⌘B)"
        brainstormButton.frame = NSRect(x: 0, y: 0, width: 30, height: 28)
        let trailing = NSView(frame: NSRect(x: 0, y: 0, width: 38, height: 28))
        trailing.addSubview(brainstormButton)
        let right = NSTitlebarAccessoryViewController()
        right.view = trailing
        right.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(right)
        editor.chrome.drawer = { [weak self] open in self?.slide(open) }
        collapse = panel.observe(\.isCollapsed) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.editor.chrome.brainstorm = !self.drawer.isCollapsed
            }
        }
    }

    @objc private func toggleBrainstorm() {
        editor.chrome.brainstorm.toggle()
    }

    private func slide(_ open: Bool) {
        brainstormButton.contentTintColor = open ? Theme.accent : Theme.soft
        if !open { editor.chrome.composing = false }
        guard drawer.isCollapsed == open else { return }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || !window.isVisible {
            drawer.isCollapsed = !open
        } else {
            drawer.animator().isCollapsed = !open
        }
    }

    func windowWillClose(_ notification: Notification) {
        editor.teardown()
        ws.quit()
        onClose?(self)
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard !ws.models.isEmpty else {
            let empty = NSMenuItem(title: "Starting \(ws.spec.name)…", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return
        }
        for model in ws.recommended {
            let i = NSMenuItem(title: model.name, action: #selector(chooseModel(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = model.id
            i.state = model == ws.model ? .on : .off
            menu.addItem(i)
        }
        if ws.models.count > ws.recommended.count {
            menu.addItem(.separator())
            let more = NSMenuItem(title: "More Models…", action: #selector(moreModels), keyEquivalent: "")
            more.target = self
            menu.addItem(more)
        }
    }

    @objc private func moreModels() { show(.cowriters) }
}

extension EditorController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(zoomIn(_:)): text.pageZoom < Self.zooms.upperBound - 0.01
        case #selector(zoomOut(_:)): text.pageZoom > Self.zooms.lowerBound + 0.01
        case #selector(actualSize(_:)): abs(text.pageZoom - 1) > 0.01
        default: true
        }
    }
}

@MainActor
final class EditorController: NSViewController {
    let ws: Workspace
    let chrome = Chrome()
    static let zooms: ClosedRange<CGFloat> = 0.7...2
    private(set) var text: Page!
    private var activeNote: Int?
    private var carded: Int?
    private var cardShown = 0
    private var hovered: Int?
    private var overCard = false
    private var monitor: Any?
    private var observer: NSObjectProtocol?
    private var holding = false
    private var toggled = false
    private var chord = false
    private var lastKey: CFAbsoluteTime = 0
    private var counted = -1
    private var tally: DispatchWorkItem?

    init(ws: Workspace) {
        self.ws = ws
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        root.wantsLayer = true
        text = Page()
        text.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(text)

        let empty = NSHostingView(rootView: EmptyState(ws: ws))
        empty.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(empty)

        let fade = Fade()
        fade.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(fade)

        let status = NSHostingView(rootView: Status(ws: ws, chrome: chrome))
        status.translatesAutoresizingMaskIntoConstraints = false
        status.sizingOptions = [.intrinsicContentSize]
        status.safeAreaRegions = []
        root.addSubview(status)

        let pill = NSHostingView(rootView: Pill(ws: ws, chrome: chrome))
        pill.translatesAutoresizingMaskIntoConstraints = false
        pill.sizingOptions = [.intrinsicContentSize]
        pill.safeAreaRegions = []
        root.addSubview(pill)

        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            text.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            text.topAnchor.constraint(equalTo: root.topAnchor),
            text.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            empty.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            empty.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -40),
            fade.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            fade.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            fade.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            fade.heightAnchor.constraint(equalToConstant: 48),
            status.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            status.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14),
            pill.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            pill.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            pill.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -32),
        ])
        view = root

        ws.attach(text)
        chrome.send = { [weak self] in self?.send(notesOnly: $0) }
        let review = text.onReview
        text.onReview = { [weak self] in
            review?()
            self?.layoutCard()
        }
        text.onEdit = { [weak self] in
            self?.ws.edited()
            self?.layoutNotes()
            self?.count()
        }
        text.onCaret = { [weak self] in
            self?.layoutCard()
            self?.count(selection: true)
        }
        text.onHover = { [weak self] id in
            guard let self, id != self.hovered else { return }
            self.hovered = id
            self.layoutCard()
        }
        text.onCardHover = { [weak self] on in
            guard let self else { return }
            self.overCard = on
            if !on { self.layoutCard() }
        }
        text.onKeep = { [weak self] id in
            guard let self, let hunk = self.ws.review.hunk(id) else { return }
            self.overCard = false
            self.ws.keep([hunk])
        }
        text.onFlip = { [weak self] id, to in
            self?.text.flip(id, to: to)
        }
        text.onRevert = { [weak self] id in
            guard let self, let hunk = self.ws.review.hunk(id) else { return }
            self.overCard = false
            self.ws.revert([hunk])
        }
        text.onApplyNote = { [weak self] id in
            guard let self, let note = self.ws.margin.first(where: { $0.id == id }) else { return }
            self.apply(note)
        }
        text.onDismissNote = { [weak self] id in
            guard let self, let note = self.ws.margin.first(where: { $0.id == id }) else { return }
            Ledger.event("note-dismissed", detail: "\(note.lens ?? "-"): \(note.note)")
            self.ws.margin.removeAll { $0.id == id }
        }
        text.onNoteHover = { [weak self] id in
            guard let self, id != self.activeNote else { return }
            self.activeNote = id
            self.layoutNotes()
        }
        text.onLoad = { [weak self] in
            self?.layoutNotes()
            self?.count()
        }
        if Prefs.zoom > 0 { text.pageZoom = Prefs.zoom }
        restyle()
        observe()
        listen()
    }

    func count(selection: Bool = false) {
        let sel = text.selectedRange()
        let marked = sel.length == 0 ? 0 : wordCount(text.buffer.substring(with: sel))
        if chrome.marked != marked { chrome.marked = marked }
        let length = text.buffer.length
        guard !selection || length != counted else { return }
        counted = length
        tally?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let words = wordCount(text.text)
            if chrome.words != words { chrome.words = words }
        }
        tally = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (chrome.words == 0 ? 0 : 0.2), execute: work)
    }

    private func restyle() {
        let face = withObservationTracking { chrome.face } onChange: { [weak self] in
            Task { @MainActor in self?.restyle() }
        }
        text.face(face.rawValue)
    }

    @objc func findInNote(_ sender: Any?) { text.find(.show) }
    @objc func replaceInNote(_ sender: Any?) { text.find(.replace) }
    @objc func findNextInNote(_ sender: Any?) { text.find(.next) }
    @objc func findPreviousInNote(_ sender: Any?) { text.find(.previous) }
    @objc func findSelection(_ sender: Any?) { text.find(.selection) }
    @objc func revealSelection(_ sender: Any?) { text.reveal(text.selectedRange()) }

    @objc func zoomIn(_ sender: Any?) { zoom(text.pageZoom * 1.1) }
    @objc func zoomOut(_ sender: Any?) { zoom(text.pageZoom / 1.1) }
    @objc func actualSize(_ sender: Any?) { zoom(1) }

    private func zoom(_ value: CGFloat) {
        let clamped = min(Self.zooms.upperBound, max(Self.zooms.lowerBound, value))
        text.pageZoom = clamped
        Prefs.zoom = clamped
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        title()
    }

    private func observe() {
        withObservationTracking {
            _ = ws.margin
            _ = ws.phase
            _ = ws.current
            _ = ws.busy
            _ = chrome.commanding
            _ = chrome.searching
            _ = chrome.brainstorm
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.title()
                self.announce()
                if !self.chrome.commanding, !self.chrome.searching, !self.chrome.composing, self.view.window?.firstResponder !== self.text {
                    self.text.focus()
                }
                self.layoutNotes()
                if case .listening = self.ws.phase { self.text.tint(self.ws.reads(for: "").range) } else { self.text.tint(nil) }
                self.afterTurn()
                self.observe()
            }
        }
    }

    private func title() {
        text.isHidden = ws.current == nil
        guard let window = view.window else { return }
        window.title = ws.current?.deletingPathExtension().lastPathComponent ?? ""
        window.representedURL = ws.current
        text.editable = ws.current != nil
    }

    private var spoken = ""
    private func announce() {
        let kind = "\(ws.phase)".prefix { $0 != "(" }
        let id = kind == "thinking" || kind == "applying" ? String(kind) : "\(ws.phase)"
        guard id != spoken else { return }
        spoken = id
        let line: String? = switch ws.phase {
        case .done(let n): n == 0 ? "Nothing to change" : n == 1 ? "1 change to review. Command Return keeps it." : "\(n) changes to review. Command Shift Return keeps them all."
        case .said(let s), .decided(let s): s
        case .failed(let s): s
        case .thinking: "Working"
        default: nil
        }
        guard let line else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: line, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    private func afterTurn() {
        switch ws.phase {
        case .said, .done:
            if chrome.coach != nil {
                chrome.coach = nil
                if Prefs.onboardStarted > 0 {
                    Ledger.event("first-edit", detail: String(format: "%.1f", Date.now.timeIntervalSince1970 - Prefs.onboardStarted))
                }
            }
            if chrome.hinting {
                chrome.hinting = false
                Prefs.spoke = true
            }
        default:
            break
        }
    }

    func command() {
        guard !ws.listener.isListening else { return }
        if !chrome.commanding {
            let sel = text.selectedRange()
            chrome.selectedWords = sel.length == 0 ? 0 : text.buffer.substring(with: sel).split(whereSeparator: \.isWhitespace).count
            chrome.recall = nil
        }
        chrome.commanding.toggle()
    }

    func toggleTalk() {
        if toggled {
            toggled = false
            release()
        } else if !holding {
            toggled = true
            press()
        }
    }

    func teardown() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let observer { NotificationCenter.default.removeObserver(observer) }
        monitor = nil
        observer = nil
    }

    private func listen() {
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.holding, !self.toggled else { return }
                self.holding = false
                self.ws.listener.cancel()
                self.ws.phase = .idle
            }
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            self?.handle(event) ?? event
        }
    }

    func handle(_ event: NSEvent) -> NSEvent? {
        guard event.window == view.window, !chrome.onboarding else { return event }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.type == .keyDown {
            let enter = event.keyCode == 36 || event.keyCode == 76
            if toggled, enter {
                toggleTalk()
                return nil
            }
            if holding, !toggled { chord = true; ws.cancelTurn(); holding = false }
            if enter, chrome.commanding, mods == .option {
                send(notesOnly: true)
                return nil
            }
            if enter, mods.isEmpty, !chrome.commanding, !chrome.composing, case .failed = ws.phase, ws.action != nil {
                ws.act()
                return nil
            }
            if event.keyCode == 123 || event.keyCode == 124, mods.isEmpty, !chrome.commanding,
               (view.window?.firstResponder as? NSView)?.isDescendant(of: text) == true, ws.flip(event.keyCode == 124) {
                return nil
            }
            if event.keyCode == 53 {
                if toggled { toggled = false; holding = false; ws.cancelTurn(); return nil }
                if chrome.commanding { chrome.commanding = false; return nil }
                if chrome.composing, (view.window?.firstResponder as? NSView)?.isDescendant(of: text) != true {
                    if ws.musing != nil { ws.cancelTurn() } else { chrome.brainstorm = false }
                    return nil
                }
                switch ws.phase {
                case .idle: break
                case .thinking, .applying: ws.cancelTurn(); return nil
                default: ws.phase = .idle; return nil
                }
            }
            return event
        }
        chrome.option = mods == .option
        let key = chrome.talkKey
        guard event.keyCode == key.keyCode, !toggled, !chrome.commanding || holding else { return event }
        let raw = event.modifierFlags.rawValue
        let down: Bool = switch key {
        case .rightOption: raw & 0x40 != 0 && event.modifierFlags.intersection([.command, .control, .shift]).isEmpty
        case .rightCommand: raw & 0x10 != 0 && event.modifierFlags.intersection([.option, .control, .shift]).isEmpty
        case .fn: event.modifierFlags.contains(.function) && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        }
        if down, !holding { press() } else if !down, holding { release() }
        return event
    }

    func send(notesOnly: Bool = false) {
        let words = chrome.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, ws.musing == nil else { return }
        chrome.draft = ""
        chrome.commanding = false
        chrome.remember(words)
        ws.ask(words, notesOnly: notesOnly)
    }

    private func press() {
        guard !ws.busy else { toggled = false; return }
        holding = true
        chord = false
        chrome.commanding = false
        ws.editor?.land()
        Task {
            guard await Listener.authorize() else {
                ws.fail("Quill needs the microphone to hear you.", remedy: ("Open Settings", {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
                }))
                holding = false
                toggled = false
                return
            }
            guard holding else { return }
            ws.phase = .listening("")
            do { try await ws.listener.start() } catch {
                ws.fail("Couldn't start listening: \(error.localizedDescription)")
                holding = false
                toggled = false
            }
        }
    }

    private func release() {
        holding = false
        guard !chord else { return }
        Task {
            let words = await ws.listener.stop()
            guard !chord else { return }
            if words.isEmpty {
                ws.phase = .idle
            } else {
                ws.ask(words)
            }
        }
    }

    private func layoutCard() {
        let id = overCard ? carded : hovered ?? ws.focused?.id
        text.focused = id
        if ws.focusID != id { ws.focusID = id }
        let hunk = id.flatMap { ws.review.hunk($0) }
        if hunk == nil { overCard = false }
        guard hunk?.id != carded || hunk?.shown != cardShown || hunk == nil else { return }
        carded = hunk?.id
        cardShown = hunk?.shown ?? 0
        text.card(hunk)
    }

    private func layoutNotes() {
        text.notes(ws.margin, active: activeNote, busy: ws.busy)
    }

    private func apply(_ note: MarginNote) {
        guard !ws.busy, !note.reply else { return }
        Ledger.event("note-applied", detail: "\(note.lens ?? "-"): \(note.note)")
        ws.margin.removeAll { $0.id == note.id }
        ws.ask("Apply your note about \"\(note.quote)\": \(note.note)")
    }
}

func stamp(_ date: Date, now: Date = .now, short: Bool = false) -> String {
    let cal = Calendar.current
    if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
    if cal.isDateInYesterday(date), !short { return "Yesterday" }
    if let days = cal.dateComponents([.day], from: cal.startOfDay(for: date), to: cal.startOfDay(for: now)).day, days < 7 {
        return date.formatted(.dateTime.weekday(short ? .abbreviated : .wide))
    }
    if cal.component(.year, from: date) == cal.component(.year, from: now) { return date.formatted(.dateTime.day().month(.abbreviated)) }
    return date.formatted(.dateTime.day().month(.abbreviated).year())
}

struct Compose: View {
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "square.and.pencil")
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(hovering ? Color.ink : Color.soft)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.ink.opacity(hovering ? 0.08 : 0.05)))
                .contentShape(Rectangle())
        }
        .buttonStyle(Press())
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .help("New Note (⌘N)")
        .accessibilityLabel("New Note")
    }
}

struct Sidebar: View {
    @Bindable var ws: Workspace
    @Bindable var chrome: Chrome
    var settings: (Pane?) -> Void = { _ in }
    @State private var renaming: Note?
    @State private var name = ""
    @State private var open = Set(Prefs.expanded)

    private func rename(_ note: Note) {
        name = note.title
        renaming = note
    }

    private func place(_ note: Note) -> String {
        let folder = note.url.deletingLastPathComponent().standardizedFileURL.path.replacingOccurrences(of: ws.vault.standardizedFileURL.path, with: "")
        let place = folder.isEmpty ? ws.title : String(folder.dropFirst())
        return "\(place) · \(stamp(note.modified, short: true))"
    }
    @FocusState private var searchFocused: Bool

    private var searching: Bool { !chrome.query.trimmingCharacters(in: .whitespaces).isEmpty }

    private func visit(_ url: URL) {
        ws.open(url)
        chrome.query = ""
        chrome.searching = false
    }

    private func highlighted(_ snippet: String) -> AttributedString {
        var text = AttributedString(snippet)
        if let match = text.range(of: chrome.query.trimmingCharacters(in: .whitespaces), options: [.caseInsensitive, .diacriticInsensitive]) {
            text[match].foregroundColor = Color.ink
            text[match].backgroundColor = Color(nsColor: Theme.selection)
        }
        return text
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                QuillWordmark(ink: .accentInk).frame(height: 21)
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.top, 4)
            .padding(.bottom, 12)
            .accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(Color.soft)
                TextField("Search notes", text: $chrome.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12.5))
                    .focused($searchFocused)
                    .onSubmit {
                        if let first = ws.matches(chrome.query).first { visit(first.note.url) }
                        chrome.query = ""
                        chrome.searching = false
                    }
                    .onExitCommand {
                        chrome.query = ""
                        chrome.searching = false
                    }
                if chrome.query.isEmpty {
                    Keycap("⌘P")
                } else {
                    Button { chrome.query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)) }
                        .buttonStyle(.plain).foregroundStyle(Color.soft).accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.ink.opacity(0.05)))
            .safeAreaInset(edge: .trailing, spacing: 6) { Compose { ws.create() } }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 4)
            Text(ws.title)
                .font(Brand.display(12.5))
                .foregroundStyle(Color.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 2)
            let hits = ws.matches(chrome.query)
            List {
                if !searching {
                    Branch(folder: Shelf(ws.notes, in: ws.vault), ws: ws, open: $open, rename: rename)
                } else {
                    ForEach(hits) { hit in
                        Button { visit(hit.note.url) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(hit.note.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.ink).lineLimit(1)
                                if let snippet = hit.snippet {
                                    Text(highlighted(snippet)).font(.system(size: 11)).foregroundStyle(Color.soft).lineLimit(2)
                                } else {
                                    Text(place(hit.note)).font(.system(size: 11)).foregroundStyle(Color.soft).lineLimit(1)
                                }
                            }
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Shade(on: hit.note.url == ws.current))
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay {
                if searching, hits.isEmpty, ws.found?.query == chrome.query.trimmingCharacters(in: .whitespaces) {
                    Text("No notes match “\(chrome.query)”").font(.system(size: 12)).foregroundStyle(Color.soft).padding(.horizontal, 14)
                }
            }
            if ws.lastReply != nil, ws.phase == .idle, !ws.margin.contains(where: \.reply) {
                Button { ws.reopen() } label: {
                    Label("Last reply", systemImage: "text.bubble")
                        .font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.soft)
                        .contentShape(Rectangle())
                }
                .buttonStyle(Press())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.bottom, 2)
                .help("Show the last reply again")
                .transition(.opacity)
            }
            AgentBadge(ws: ws, settings: settings)
        }
        .background(Color.sheet)
        .onChange(of: chrome.query, initial: true) { _, query in ws.search(query) }
        .onChange(of: ws.notes) { ws.search(chrome.query) }
        .onChange(of: chrome.searching) { _, on in searchFocused = on }
        .onChange(of: open) { Prefs.expanded = Array(open) }
        .onChange(of: ws.current, initial: true) { _, url in
            guard let url else { return }
            var folder = url.deletingLastPathComponent()
            while folder.path.count > ws.vault.path.count, folder.path.hasPrefix(ws.vault.path) {
                open.insert(folder.path)
                folder = folder.deletingLastPathComponent()
            }
        }
        .onChange(of: searchFocused) { _, on in if !on { chrome.searching = false } }
        .alert("Rename note", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $name)
            Button("Rename") {
                if let r = renaming, let problem = ws.rename(r, to: name) { ws.fail(problem) }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }
}

final class Fade: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSGradient(colors: [Theme.paper, Theme.paper.withAlphaComponent(0.85), Theme.paper.withAlphaComponent(0)], atLocations: [0, 0.3, 1], colorSpace: .sRGB)?
            .draw(in: bounds, angle: 90)
    }

    override func viewDidChangeEffectiveAppearance() {
        needsDisplay = true
    }
}

struct Status: View {
    var ws: Workspace
    var chrome: Chrome

    var body: some View {
        let shown = ws.current != nil && ws.phase == .idle && !chrome.commanding && chrome.words > 0
        HStack(spacing: 14) {
            if chrome.marked > 0 {
                Text("\(chrome.marked.formatted()) of \(chrome.words.formatted()) words")
            } else {
                Text(chrome.words == 1 ? "1 word" : "\(chrome.words.formatted()) words")
                Text("\(max(1, Int((Double(chrome.words) / 230).rounded(.up)))) min read")
            }
        }
        .font(.system(size: 11.5).monospacedDigit())
        .foregroundStyle(Color.soft.opacity(0.85))
        .opacity(shown ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: shown)
        .allowsHitTesting(false)
    }
}

struct Shelf: Identifiable {
    var url: URL
    var folders: [Shelf]
    var notes: [Note]
    var id: URL { url }
    var name: String { url.lastPathComponent }

    init(_ all: [Note], in root: URL) {
        url = root
        let base = root.standardizedFileURL.path
        var direct: [Note] = []
        var nested: [String: [Note]] = [:]
        for note in all {
            let rest = note.url.standardizedFileURL.path.dropFirst(base.count + 1)
            if let slash = rest.firstIndex(of: "/") {
                nested[String(rest[..<slash]), default: []].append(note)
            } else {
                direct.append(note)
            }
        }
        notes = direct.sorted { $0.modified > $1.modified }
        folders = nested.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { Shelf(nested[$0]!, in: root.appending(path: $0)) }
    }
}

struct Shade: View {
    var on: Bool
    var hovering = false

    var body: some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(on ? Color(nsColor: Theme.selection) : Color.ink.opacity(hovering ? 0.045 : 0))
            .padding(.horizontal, 10)
            .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

struct Branch: View {
    var folder: Shelf
    @Bindable var ws: Workspace
    @Binding var open: Set<String>
    var rename: (Note) -> Void

    var body: some View {
        ForEach(folder.folders) { sub in
            DisclosureGroup(isExpanded: Binding(get: { open.contains(sub.url.path) }, set: { if $0 { open.insert(sub.url.path) } else { open.remove(sub.url.path) } })) {
                Branch(folder: sub, ws: ws, open: $open, rename: rename)
            } label: {
                Label {
                    Text(sub.name).font(.system(size: 13)).foregroundStyle(Color.ink).lineLimit(1)
                } icon: {
                    Image(systemName: "folder").font(.system(size: 12, weight: .light)).foregroundStyle(Color.soft)
                }
                .contextMenu {
                    Button("New Note Here") { ws.create(in: sub.url) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([sub.url]) }
                }
            }
        }
        ForEach(folder.notes) { note in
            NoteRow(note: note, current: ws.current == note.url) { ws.open(note.url) }
                .contextMenu {
                    Button("Rename…") { rename(note) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([note.url]) }
                    Divider()
                    Button("Move to Trash", role: .destructive) { ws.trash(note) }
                }
        }
    }
}

struct NoteRow: View {
    var note: Note
    var current: Bool
    var open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Label {
                    Text(note.title).font(.system(size: 13, weight: current ? .semibold : .regular)).foregroundStyle(Color.ink).lineLimit(1)
                } icon: {
                    Image(systemName: "doc.text").font(.system(size: 12, weight: .light)).foregroundStyle(current ? Color.ink : Color.soft)
                }
                .layoutPriority(1)
                Spacer(minLength: 4)
                TimelineView(.everyMinute) { _ in
                    Text(stamp(note.modified, short: true))
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(Color.soft)
                .opacity(hovering ? 1 : 0)
            }
            .padding(.vertical, 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .listRowBackground(Shade(on: current, hovering: hovering))
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

struct EmptyState: View {
    var ws: Workspace
    var body: some View {
        if ws.current == nil {
            VStack(spacing: 18) {
                QuillMark(ink: Color.accentInk.opacity(0.22)).frame(height: 92)
                    .padding(.bottom, 6)
                Text(ws.notes.isEmpty ? "No notes yet" : "No note open")
                    .font(Brand.display(17, .medium)).foregroundStyle(Color.ink)
                Button { ws.create() } label: {
                    HStack(spacing: 8) { Text("New note"); Text("⌘N").opacity(0.6) }
                        .padding(.horizontal, 18).frame(height: 36)
                        .foregroundStyle(Color(nsColor: Theme.onAccent))
                        .background(Capsule().fill(Color.accentInk))
                }
                .buttonStyle(Press())
                .font(Brand.display(13.5, .semibold))
            }
        }
    }
}

struct AgentBadge: View {
    @Bindable var ws: Workspace
    var settings: (Pane?) -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    private var state: (Color, String?) {
        if ws.musing != nil { return (.accentInk, "Brainstorming") }
        switch ws.phase {
        case .listening: return (.accentInk, "Listening")
        case .thinking, .applying: return (.accentInk, "Working")
        case .failed: return (.redInk, "Needs attention")
        default: break
        }
        switch ws.available(ws.spec) {
        case true?: return (.soft, nil)
        case false?: return (.redInk, ws.spec.missing)
        case nil: return (.faint, nil)
        }
    }

    private var detail: String {
        [ws.model?.name, ws.company.isEmpty ? nil : "with " + ws.company.map(\.name).joined(separator: ", ")]
            .compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        let (dot, note) = state
        Menu {
            if ws.models.isEmpty {
                Text(ws.busy ? "Connecting…" : "Models load when \(ws.spec.name) connects")
            } else {
                Picker("Model", selection: Binding(get: { ws.model?.id ?? "" }, set: { ws.choose(model: $0) })) {
                    ForEach(ws.recommended) { m in Text(m.name).tag(m.id) }
                }
                .pickerStyle(.inline)
                if ws.models.count > ws.recommended.count {
                    Button("More Models…") { settings(.cowriters) }
                }
            }
            Divider()
            Menu("Co-writer") {
                Picker("Co-writer", selection: $ws.agentID) {
                    ForEach(AgentSpec.all) { spec in
                        Label {
                            Text(spec.name)
                        } icon: {
                            if let image = Mark.image(spec, dark: scheme == .dark) { Image(nsImage: image) }
                        }
                        .tag(spec.id)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Menu("Also Ask") {
                ForEach(AgentSpec.all.filter { $0.id != ws.agentID }) { spec in
                    Toggle(isOn: Binding(get: { ws.crew.contains(spec.id) }, set: { _ in ws.toggle(mate: spec.id) })) {
                        Label {
                            Text(spec.name)
                        } icon: {
                            if let image = Mark.image(spec, dark: scheme == .dark) { Image(nsImage: image) }
                        }
                    }
                    .disabled(ws.available(spec) == false)
                }
            }
            Button("Settings…") { settings(nil) }
        } label: {
            HStack(spacing: 9) {
                Mark(spec: ws.spec, size: 16)
                    .frame(width: 26, height: 26)
                    .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: Theme.paper)))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color(nsColor: Theme.rule), lineWidth: 0.5))
                    .overlay(alignment: .bottomTrailing) {
                        Circle().fill(dot).frame(width: 7, height: 7)
                            .overlay(Circle().strokeBorder(Color(nsColor: Theme.sheet), lineWidth: 1.5))
                            .offset(x: 2, y: 2)
                    }
                VStack(alignment: .leading, spacing: 1) {
                    Text(ws.spec.name).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.ink)
                    Text(note ?? detail)
                        .font(.system(size: 11)).foregroundStyle(note == nil ? Color.soft : dot)
                }
                .lineLimit(1)
                .layoutPriority(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.soft)
                    .opacity(hovering ? 1 : 0.6)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.ink.opacity(hovering ? 0.06 : 0)))
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .help("Co-writer and model")
        .accessibilityLabel("\(ws.spec.name)\(ws.company.isEmpty ? "" : ", also asking " + ws.company.map(\.name).joined(separator: ", ")), \(note ?? detail)")
    }
}
