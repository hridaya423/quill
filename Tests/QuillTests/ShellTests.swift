import AppKit
import SwiftUI
import Testing
@testable import Quill

@MainActor
struct ShellTests {
    static func items(_ menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { [$0] + ($0.submenu.map(items) ?? []) }
    }

    static func enabled(_ item: NSMenuItem, from start: NSResponder?) -> Bool {
        guard let action = item.action else { return false }
        var at = start
        while let r = at {
            if r.responds(to: action) {
                if let v = r as? NSMenuItemValidation { return v.validateMenuItem(item) }
                if let v = r as? NSUserInterfaceValidations { return v.validateUserInterfaceItem(item) }
                return true
            }
            at = r.nextResponder
        }
        return false
    }

    static func pixels(_ view: NSView) -> Data? {
        view.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep.tiffRepresentation
    }

    static func desk(_ editor: EditorController) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentViewController = editor
        NSApplication.shared.setActivationPolicy(.accessory)
        w.orderFront(nil)
        w.setFrameOrigin(NSPoint(x: -6000, y: 200))
        return w
    }

    @Test func everyShortcutIsAMenuKeyAndInTheReadme() throws {
        let menu = Self.items(AppDelegate().menu())
        let readme = try String(contentsOf: URL(fileURLWithPath: #filePath).appending(path: "../../../README.md").standardizedFileURL, encoding: .utf8).replacingOccurrences(of: "\u{FE0E}", with: "")
        for s in Shortcut.all {
            #expect(!s.inMenu || menu.contains { $0.keyEquivalent == s.key && $0.keyEquivalentModifierMask == s.mods }, "\(s.title) \(s.keys)")
            #expect(readme.contains("| \(s.keys) |"), "README lacks \(s.keys)")
        }
    }

    @Test func findItemsWorkWhenANoteIsOpen() async throws {
        let ws = Workspace(vault: try Snapshots.vault())
        let editor = EditorController(ws: ws)
        let w = Self.desk(editor)
        defer { w.close() }
        try await until(8) { editor.text.ready }
        editor.text.load("one two one two one")
        try await until { editor.text.text.hasPrefix("one") }
        w.makeFirstResponder(editor.text)
        let edit = AppDelegate().menu().items.compactMap(\.submenu).first { $0.title == "Edit" }!
        let find = edit.items.first { $0.title == "Find" }!.submenu!
        for item in find.items where !item.isSeparatorItem {
            #expect(Self.enabled(item, from: w.firstResponder), "\(item.title)")
        }
        editor.text.setSelectedRange(NSRange(location: 4, length: 3))
        try await until { editor.text.selectedRange() == NSRange(location: 4, length: 3) }
        NSApp.sendAction(find.items.first { $0.title == "Find…" }!.action!, to: editor, from: nil)
        try await until { (try? await editor.text.evaluateJavaScript("!!document.querySelector('.cm-search')")) as? Bool == true }
        NSApp.sendAction(find.items.first { $0.title == "Find Next" }!.action!, to: editor, from: nil)
        try await until { editor.text.selectedRange().location == 12 }
        NSApp.sendAction(find.items.first { $0.title == "Find Previous" }!.action!, to: editor, from: nil)
        try await until { editor.text.selectedRange().location == 4 }
        #expect(find.items.contains { $0.title == "Find and Replace…" && $0.keyEquivalent == "f" && $0.keyEquivalentModifierMask == [.command, .option] })
        #expect(find.items.contains { $0.title == "Use Selection for Find" && $0.keyEquivalent == "e" && $0.keyEquivalentModifierMask == .command })
        NSApp.sendAction(find.items.first { $0.title == "Find and Replace…" }!.action!, to: editor, from: nil)
        try await until { (try? await editor.text.evaluateJavaScript("getComputedStyle(document.querySelector('.cm-search [name=replace]')).display")) as? String != "none" }
        editor.text.setSelectedRange(NSRange(location: 0, length: 3))
        try await until { editor.text.selectedRange() == NSRange(location: 0, length: 3) }
        NSApp.sendAction(find.items.first { $0.title == "Use Selection for Find" }!.action!, to: editor, from: nil)
        try await until { (try? await editor.text.evaluateJavaScript("document.querySelector('.cm-search [name=search]').value")) as? String == "one" }
    }

    @Test func pillNamesTheChosenTalkKey() async throws {
        let ws = Workspace(vault: try Snapshots.vault())
        let chrome = Quill.Chrome()
        chrome.talkKey = .rightOption
        chrome.hinting = true
        let host = NSHostingView(rootView: Pill(ws: ws, chrome: chrome))
        host.frame = NSRect(x: 0, y: 0, width: 600, height: 120)
        let w = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        NSApplication.shared.setActivationPolicy(.accessory)
        w.orderFront(nil)
        w.setFrameOrigin(NSPoint(x: -6000, y: 200))
        defer { w.close() }
        var before = Self.pixels(host)
        try await until {
            try? await Task.sleep(for: .milliseconds(150))
            let now = Self.pixels(host)
            defer { before = now }
            return now == before
        }
        chrome.talkKey = .fn
        try await until { Self.pixels(host) != before }
        chrome.talkKey = .rightOption
    }

    @Test func settingsReachEveryWindow() async throws {
        let home = Desk(root: try Snapshots.vault(), home: true, cascadeFrom: nil) { _ in }
        let other = Desk(root: try Snapshots.vault(), home: false, cascadeFrom: nil) { _ in }
        defer { home.window.close(); other.window.close() }
        home.ws.agentID = "api"
        AppDelegate.spread(home, to: [home, other])
        #expect(other.ws.agentID == "api")
        home.ws.agentID = "claude"
        AppDelegate.spread(home, to: [home, other])
        #expect(other.ws.agentID == "claude")
        AppDelegate.follow(home) { [home, other] }
        home.editor.chrome.talkKey = .fn
        home.editor.chrome.face = .serif
        try await until { other.editor.chrome.talkKey == .fn && other.editor.chrome.face == .serif }
        home.editor.chrome.talkKey = .rightOption
        home.editor.chrome.face = .sans
        try await until { other.editor.chrome.talkKey == .rightOption && other.editor.chrome.face == .sans }
    }
}
