import AppKit
import Foundation
import Testing
@testable import Quill

@MainActor
struct SafetyTests {
    func vault() throws -> URL {
        let vault = FileManager.default.temporaryDirectory.appending(path: "quill-safe-\(UUID().uuidString)/notes")
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try "# Other\n".write(to: vault.appending(path: "Other.md"), atomically: true, encoding: .utf8)
        return vault
    }

    @Test func aWikilinkNeverCreatesAFileOutsideTheFolder() async throws {
        let vault = try vault()
        let ws = Workspace(vault: vault)
        let (v, window) = try await openPage("")
        defer { window.close() }
        ws.editor = v
        ws.refresh()
        ws.open(vault.appending(path: "Other.md"))
        ws.follow("../escaped")
        ws.follow("sub/../../escaped two")
        let outside = try FileManager.default.contentsOfDirectory(atPath: vault.deletingLastPathComponent().path)
        #expect(outside == ["notes"])
        #expect(ws.current == vault.appending(path: "Other.md"))
        ws.follow("Ideas/First")
        #expect(FileManager.default.fileExists(atPath: vault.appending(path: "Ideas/First.md").path))
    }

    @Test func aNoteThatIsNotUTF8IsLeftAlone() async throws {
        let vault = try vault()
        let odd = vault.appending(path: "odd.md")
        let bytes = Data([0xFF, 0xFE, 0x48, 0x00, 0x69, 0x00])
        try bytes.write(to: odd)
        let ws = Workspace(vault: vault)
        let (v, window) = try await openPage("")
        defer { window.close() }
        ws.editor = v
        ws.refresh()
        ws.open(vault.appending(path: "Other.md"))
        ws.open(odd)
        #expect(ws.current == vault.appending(path: "Other.md"))
        if case .failed = ws.phase {} else { Issue.record("expected a failure message, got \(ws.phase)") }
        try await type(v, "typed ", at: 0)
        ws.edited()
        ws.flushSave()
        #expect(try Data(contentsOf: odd) == bytes)
    }

    @Test func renamingInAFolderWindowLeavesTheHomeWindowsLastNote() async throws {
        let vault = try vault()
        let before = Prefs.last
        defer { Prefs.last = before }
        Prefs.last = "/sentinel.md"
        let ws = Workspace(vault: vault, home: false)
        let (v, window) = try await openPage("")
        defer { window.close() }
        ws.editor = v
        ws.refresh()
        let note = vault.appending(path: "Other.md")
        ws.open(note)
        #expect(ws.rename(Note(url: note, modified: .now), to: "Renamed") == nil)
        let renamed = vault.appending(path: "Renamed.md").path
        #expect(Prefs.last != renamed)
        #expect(Prefs.last(in: vault.path) == renamed)
    }

    @Test func theVoiceCorpusSkipsDependencyFolders() throws {
        let vault = try vault()
        let deps = vault.appending(path: "node_modules/pkg")
        try FileManager.default.createDirectory(at: deps, withIntermediateDirectories: true)
        try "# Not mine\n".write(to: deps.appending(path: "README.md"), atomically: true, encoding: .utf8)
        #expect(VoiceKeeper.corpus([vault]) == ["# Other\n"])
    }

    @Test func readingABigFileStopsAtTheLimit() throws {
        let vault = try vault()
        let big = vault.appending(path: "big.txt")
        try String(repeating: "a", count: 1_000_000).write(to: big, atomically: true, encoding: .utf8)
        let cut = Toolbox.read(big)
        #expect(cut.hasPrefix(String(repeating: "a", count: 60_000) + "\n[cut at 60000 characters"))
        #expect(cut.count < 60_100)
        #expect(Toolbox.read(vault.appending(path: "Other.md")) == "# Other\n")
        let binary = vault.appending(path: "blob.bin")
        try Data([0x61, 0x00, 0x62]).write(to: binary)
        #expect(Toolbox.read(binary) == "blob.bin isn't a text file.")
    }
}
