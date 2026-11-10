import CryptoKit
import Foundation
import Testing
@testable import Quill

@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["QUILL_REGISTRY"] != nil))
func registryInstallsAVerifiedArchiveOnce() async throws {
    let argv = try await Registry.argv("opencode", local: nil)
    #expect(argv.last == "acp")
    #expect(FileManager.default.isExecutableFile(atPath: argv[0]))
    let start = Date()
    #expect(try await Registry.argv("opencode", local: nil) == argv)
    #expect(Date().timeIntervalSince(start) < 1)
}

@MainActor
struct InstallTests {
    func archive(_ make: (URL) throws -> Void) throws -> (URL, String) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quill-install-\(UUID().uuidString)")
        let src = dir.appending(path: "src/bin")
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try "#!/bin/sh\necho hi\n".write(to: src.appending(path: "tool"), atomically: true, encoding: .utf8)
        let out = dir.appending(path: "tool.tar.gz")
        try make(out)
        if !FileManager.default.fileExists(atPath: out.path) {
            let tar = Process()
            tar.executableURL = URL(fileURLWithPath: "/usr/bin/tar")
            tar.arguments = ["-czf", out.path, "-C", dir.appending(path: "src").path, "bin"]
            try tar.run()
            tar.waitUntilExit()
        }
        let sha = SHA256.hash(data: try Data(contentsOf: out)).map { String(format: "%02x", $0) }.joined()
        return (out, sha)
    }

    @Test func aDownloadThatFailsItsChecksumIsRefused() async throws {
        let (tar, sha) = try archive { _ in }
        let id = "fake-\(UUID().uuidString)"
        let wrong = Registry.Archive(archive: tar, cmd: "bin/tool", args: nil, sha256: String(repeating: "0", count: 64))
        await #expect { try await Registry.install(id, wrong) } throws: { ($0 as? AgentError)?.message.contains("checksum") == true }
        #expect(!FileManager.default.fileExists(atPath: Registry.cache.appending(path: id).appending(path: wrong.sha256!).path))
        let right = Registry.Archive(archive: tar, cmd: "bin/tool", args: nil, sha256: sha)
        let command = try await Registry.install(id, right)
        #expect(FileManager.default.isExecutableFile(atPath: command.path))
        #expect(command.path.hasSuffix("\(id)/\(sha)/bin/tool"))
    }

    @Test func anArchiveThatWillNotUnpackLeavesNothingInstalled() async throws {
        let (junk, sha) = try archive { out in try Data("not an archive".utf8).write(to: out) }
        let id = "fake-\(UUID().uuidString)"
        let entry = Registry.Archive(archive: junk, cmd: "bin/tool", args: nil, sha256: sha)
        await #expect(throws: AgentError.self) { try await Registry.install(id, entry) }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: Registry.cache.appending(path: id).path)) ?? [] == [])
    }
}
