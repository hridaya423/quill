import Foundation
import Testing
import QuillCore
@testable import Quill

@MainActor
final class Distiller: ScriptedAgent {
    var answers: [String?] = []

    override func send(_ prompt: String, file: URL?, base: String, links: [URL], events: @escaping @MainActor (AgentEvent) -> Void) async throws {
        prompts.append(prompt)
        guard let answer = answers.removeFirst() else { throw AgentError(message: "The co-writer stopped.") }
        events(.text(answer))
    }
}

@MainActor
struct KeeperTests {
    func keeper(_ agent: Distiller) throws -> (VoiceKeeper, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quill-keeper-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ledger = dir.appending(path: "turns.jsonl")
        let keeper = VoiceKeeper(vault: dir, ledger: ledger) { agent }
        try voiceDocument(existing: nil, learned: "- Keep sentences short. Example: “We ship.”").write(to: keeper.url, atomically: true, encoding: .utf8)
        return (keeper, ledger)
    }

    func record(_ request: String, to ledger: URL) {
        let e = Exchange(request: request, before: "a", proposed: "b", final: "b", outcome: .kept)
        Ledger.append(TurnRecord(id: UUID().uuidString, at: .now, note: "n.md", request: request, mode: "guided", agent: "claude", held: [], retried: false, exchanges: [e]), to: ledger)
    }

    @Test func aFailedLessonWaitsForFiveMoreRequests() async throws {
        let agent = Distiller([])
        agent.answers = [nil, "- Keep sentences short. Example: “We ship.”\n- Cut hedges. Example: “We build.”"]
        let (keeper, ledger) = try keeper(agent)
        for n in 0..<4 { record("ask \(n)", to: ledger) }
        #expect(keeper.distillIfDue() == nil)
        record("ask 4", to: ledger)
        await keeper.distillIfDue()?.value
        #expect(agent.prompts.count == 1)
        for n in 5..<9 {
            record("ask \(n)", to: ledger)
            #expect(keeper.distillIfDue() == nil)
        }
        record("ask 9", to: ledger)
        await keeper.distillIfDue()?.value
        #expect(agent.prompts.count == 2)
        #expect(agent.prompts[1].contains("request: ask 0"))
        #expect(keeper.learned == ["Cut hedges."])
        let voice = try String(contentsOf: keeper.url, encoding: .utf8)
        #expect(section(.learned, in: voice)?.contains("Cut hedges.") == true)
    }

    @Test func learningReadsOnlyWhatItHasNotRead() async throws {
        let agent = Distiller([])
        agent.answers = ["- Keep sentences short. Example: “We ship.”", "- Lead with the verb. Example: “Ship it.”"]
        let (keeper, ledger) = try keeper(agent)
        for n in 0..<5 { record("old \(n)", to: ledger) }
        await keeper.distillIfDue()?.value
        #expect(keeper.learned.isEmpty)
        for n in 0..<5 { record("new \(n)", to: ledger) }
        await keeper.distillIfDue()?.value
        #expect(agent.prompts.count == 2)
        #expect(agent.prompts[1].contains("request: new 0"))
        #expect(!agent.prompts[1].contains("request: old"))
        #expect(keeper.progress.offset == (try Data(contentsOf: ledger)).count)
    }

    @Test func whatWasLearnedCanBeTakenBack() async throws {
        let agent = Distiller([])
        agent.answers = ["- Keep sentences short. Example: “We ship.”\n- Never open with a question. Example: “We build tools.”"]
        let (keeper, ledger) = try keeper(agent)
        let before = try String(contentsOf: keeper.url, encoding: .utf8)
        var told: [[String]] = []
        keeper.onLearned = { told.append($0) }
        for n in 0..<5 { record("ask \(n)", to: ledger) }
        await keeper.distillIfDue()?.value
        #expect(keeper.learned == ["Never open with a question."])
        #expect(try String(contentsOf: keeper.url, encoding: .utf8) != before)
        keeper.forget()
        #expect(try String(contentsOf: keeper.url, encoding: .utf8) == before)
        #expect(keeper.learned.isEmpty)
        #expect(told == [["Never open with a question."], []])
    }

    @Test func theAgentLogRollsOverAtFiveMegabytes() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quill-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appending(path: "agent.log")
        let chunk = Data(repeating: 0x61, count: 1_000_000)
        for _ in 0..<12 { Log.append(chunk, to: file) }
        let size = { (url: URL) in (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0 }
        #expect(try size(file) <= Log.cap)
        #expect(try size(file.appendingPathExtension("1")) <= Log.cap)
        #expect(try size(file) + size(file.appendingPathExtension("1")) >= 7_000_000)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["agent.log", "agent.log.1"])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["QUILL_SUPPORT"] != nil)) func theAgentLogFollowsTheSupportFolder() {
        #expect(Log.dir == Ledger.dir)
    }
}
