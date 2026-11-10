import Foundation
import Testing
@testable import Quill

private let acpPeer = #"""
import sys, json
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def chunk(t):
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": t}}}})
def done(i, why="end_turn"):
    send({"jsonrpc": "2.0", "id": i, "result": {"stopReason": why}})
slow = None
asked = {}
for line in sys.stdin:
    m = json.loads(line)
    meth, i = m.get("method"), m.get("id")
    if meth is None:
        prompt, kind = asked.pop(i)
        if kind == "write":
            chunk("refused" if "error" in m else "wrote")
        else:
            chunk(m["result"]["outcome"].get("optionId", "none"))
        done(prompt)
    elif meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {"protocolVersion": 1}})
    elif meth == "session/new":
        send({"jsonrpc": "2.0", "id": i, "result": {"sessionId": "s1"}})
    elif meth == "session/cancel":
        chunk("late")
        if slow is not None:
            done(slow, "cancelled")
            slow = None
    elif meth == "session/prompt":
        text = m["params"]["prompt"][0]["text"]
        if text == "hello":
            chunk("hi"); done(i)
        elif text == "slow":
            chunk("old"); slow = i
        elif text == "garble":
            sys.stdout.write("not json{\n"); sys.stdout.flush()
            send({"jsonrpc": "2.0", "id": 999, "result": 5})
            send({"jsonrpc": "2.0", "method": "session/update", "params": [1, 2]})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": 7}}})
            send({"jsonrpc": "2.0", "id": "odd", "error": "nope"})
            chunk("ok"); done(i)
        elif text.startswith("write:"):
            asked[500 + i] = (i, "write")
            send({"jsonrpc": "2.0", "id": 500 + i, "method": "fs/write_text_file", "params": {"sessionId": "s1", "path": text[6:], "content": "new"}})
        elif text.startswith("fetch:"):
            asked[500 + i] = (i, "fetch")
            send({"jsonrpc": "2.0", "id": 500 + i, "method": "session/request_permission", "params": {"sessionId": "s1",
                  "toolCall": {"toolCallId": "c1", "kind": "fetch", "rawInput": {"url": text[6:]}},
                  "options": [{"optionId": "yes", "kind": "allow_once", "name": "Allow"}, {"optionId": "no", "kind": "reject_once", "name": "Reject"}]}})
"""#

private let codexPeer = #"""
import sys, json
def send(o):
    sys.stdout.write(json.dumps(o) + "\n"); sys.stdout.flush()
def delta(t, s):
    send({"jsonrpc": "2.0", "method": "item/agentMessage/delta", "params": {"threadId": "th", "turnId": t, "itemId": "i", "delta": s}})
def completed(t, status, error=None):
    turn = {"id": t, "status": status}
    if error: turn["error"] = {"message": error}
    send({"jsonrpc": "2.0", "method": "turn/completed", "params": {"threadId": "th", "turn": turn}})
n = 0
slow = None
for line in sys.stdin:
    m = json.loads(line)
    meth, i = m.get("method"), m.get("id")
    if meth == "initialize":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
    elif meth == "model/list":
        send({"jsonrpc": "2.0", "id": i, "result": {"data": [{"id": "m1", "displayName": "M1", "isDefault": True}]}})
    elif meth == "thread/start":
        send({"jsonrpc": "2.0", "id": i, "result": {"thread": {"id": "th"}, "model": "m1"}})
    elif meth == "turn/interrupt":
        send({"jsonrpc": "2.0", "id": i, "result": {}})
    elif meth == "turn/start":
        n += 1
        t = "t%d" % n
        text = m["params"]["input"][0]["text"]
        send({"jsonrpc": "2.0", "id": i, "result": {"turn": {"id": t}}})
        if text == "hello":
            delta(t, "hi"); completed(t, "completed")
        elif text == "slow":
            delta(t, "old"); slow = t
        elif text == "next":
            delta(slow, "late"); completed(slow, "interrupted")
            delta(t, "new"); completed(t, "completed")
        elif text == "garble":
            sys.stdout.write("{{{\n"); sys.stdout.flush()
            send({"jsonrpc": "2.0", "method": "turn/completed", "params": {"turn": "x"}})
            send({"jsonrpc": "2.0", "method": "item/agentMessage/delta", "params": {"turnId": 3}})
            delta(t, "ok"); completed(t, "completed")
        elif text == "fail":
            completed(t, "failed", "You've hit your usage limit.")
"""#

@MainActor
@Suite(.serialized)
struct PeerTests {
    func peer(_ source: String) throws -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appending(path: "quill-peer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let script = dir.appending(path: "peer.py")
        try source.write(to: script, atomically: true, encoding: .utf8)
        return (dir, script)
    }

    @Test(.timeLimit(.minutes(1))) func anACPTurnStopsThenTheNextOneWorks() async throws {
        let (dir, script) = try peer(acpPeer)
        let agent = ACPAgent(launch: { ["/usr/bin/python3", "-u", script.path] }, preferred: nil)
        defer { agent.shutdown() }
        try await agent.prepare(cwd: dir, readable: [])

        var said: [String] = []
        try await agent.send("hello", file: nil, base: "", links: []) { if case .text(let t) = $0 { said.append(t) } }
        #expect(said == ["hi"])

        var first: [String] = []
        var returned = false
        Task {
            try? await agent.send("slow", file: nil, base: "", links: []) { if case .text(let t) = $0 { first.append(t) } }
            returned = true
        }
        try await until(10) { first == ["old"] }
        agent.cancel()
        let file = dir.appending(path: "note.md")
        try "old".write(to: file, atomically: true, encoding: .utf8)
        var second: [String] = []
        try await agent.send("write:\(file.path)", file: file, base: "", links: []) { if case .text(let t) = $0 { second.append(t) } }
        try await until(10) { returned }
        #expect(first == ["old"])
        #expect(second == ["wrote"])
        #expect(try String(contentsOf: file, encoding: .utf8) == "new")
    }

    @Test(.timeLimit(.minutes(1))) func aCoWriterThatDiesSaysItsName() async throws {
        let (dir, _) = try peer("")
        let named = ACPAgent(name: "Claude Code", launch: { ["/bin/sh", "-c", "read x"] }, preferred: nil)
        defer { named.shutdown() }
        let error = await #expect(throws: AgentError.self) { try await named.prepare(cwd: dir, readable: []) }
        #expect(error?.message == "Claude Code stopped. Check that it's installed and signed in.")
        #expect(failure("Please log in").message == "Your co-writer needs you to sign in. Run it once in Terminal to log in.")
        #expect(failure("Please log in", by: "Codex").message == "Codex needs you to sign in. Run it once in Terminal to log in.")
    }

    @Test(.timeLimit(.minutes(1))) func anACPPeerThatSendsJunkStillFinishes() async throws {
        let (dir, script) = try peer(acpPeer)
        let agent = ACPAgent(launch: { ["/usr/bin/python3", "-u", script.path] }, preferred: nil)
        defer { agent.shutdown() }
        try await agent.prepare(cwd: dir, readable: [])
        var said: [String] = []
        try await agent.send("garble", file: nil, base: "", links: []) { if case .text(let t) = $0 { said.append(t) } }
        #expect(said == ["ok"])
    }

    @Test(.timeLimit(.minutes(1))) func anACPFetchIsAllowedOnlyForTheWritersLinks() async throws {
        let (dir, script) = try peer(acpPeer)
        let agent = ACPAgent(launch: { ["/usr/bin/python3", "-u", script.path] }, preferred: nil)
        defer { agent.shutdown() }
        try await agent.prepare(cwd: dir, readable: [])
        let brief = URL(string: "https://www.lu.ma/hack")!
        var said: [String] = []
        try await agent.send("fetch:https://lu.ma/hack/rules", file: nil, base: "", links: [brief]) { if case .text(let t) = $0 { said.append(t) } }
        try await agent.send("fetch:https://evil.example/steal", file: nil, base: "", links: [brief]) { if case .text(let t) = $0 { said.append(t) } }
        #expect(said == ["yes", "no"])
    }

    @Test(.timeLimit(.minutes(1))) func aCodexTurnStopsThenTheNextOneWorks() async throws {
        let (dir, script) = try peer(codexPeer)
        let agent = CodexAgent(argv: ["/usr/bin/python3", "-u", script.path], preferred: nil)
        defer { agent.shutdown() }
        try await agent.prepare(cwd: dir, readable: [])

        var said: [String] = []
        try await agent.send("hello", file: nil, base: "", links: []) { if case .text(let t) = $0 { said.append(t) } }
        #expect(said == ["hi"])

        var first: [String] = []
        var returned = false
        Task {
            try? await agent.send("slow", file: nil, base: "", links: []) { if case .text(let t) = $0 { first.append(t) } }
            returned = true
        }
        try await until(10) { first == ["old"] }
        agent.cancel()
        var second: [String] = []
        try await agent.send("next", file: nil, base: "", links: []) { if case .text(let t) = $0 { second.append(t) } }
        try await until(10) { returned }
        #expect(first == ["old"])
        #expect(second == ["new"])
    }

    @Test(.timeLimit(.minutes(1))) func aCodexPeerThatSendsJunkStillFinishes() async throws {
        let (dir, script) = try peer(codexPeer)
        let agent = CodexAgent(argv: ["/usr/bin/python3", "-u", script.path], preferred: nil)
        defer { agent.shutdown() }
        try await agent.prepare(cwd: dir, readable: [])
        var said: [String] = []
        try await agent.send("garble", file: nil, base: "", links: []) { if case .text(let t) = $0 { said.append(t) } }
        #expect(said == ["ok"])
        await #expect {
            try await agent.send("fail", file: nil, base: "", links: []) { _ in }
        } throws: { ($0 as? AgentError)?.recovery == .another }
    }
}

final class Silent: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var asked = false
    nonisolated(unsafe) static var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "chat.quill.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { Self.stopped = true }

    override func startLoading() {
        guard request.url?.path.hasSuffix("/models") == true else {
            Self.asked = true
            return
        }
        let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: ok, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"data": [{"id": "chat-model"}]}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Test(.timeLimit(.minutes(1))) func anAPIRequestStopsBeforeItsFirstByte() async throws {
    URLProtocol.registerClass(Silent.self)
    defer { URLProtocol.unregisterClass(Silent.self) }
    let agent = ChatAgent(id: "api", base: "https://chat.quill.test/v1", effort: false, preferred: nil)
    var threw = false
    Task {
        do { try await agent.send("hi", file: nil, base: "", links: []) { _ in } } catch { threw = true }
    }
    try await until(10) { Silent.asked }
    agent.cancel()
    try await until(5) { threw }
    #expect(threw)
    #expect(Silent.stopped)
}

final class Recorder: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var url: URL?
    nonisolated(unsafe) static var body = ""

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "anthropic.quill.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.url = request.url
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while case let n = stream.read(&chunk, maxLength: chunk.count), n > 0 { data.append(chunk, count: n) }
            stream.close()
            Self.body = String(decoding: data, as: UTF8.self)
        }
        let denied = HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: denied, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Test(.timeLimit(.minutes(1))) func anAnthropicRequestGoesToTheEndpointWithTheNoteInTheBody() async throws {
    URLProtocol.registerClass(Recorder.self)
    defer { URLProtocol.unregisterClass(Recorder.self) }
    let keyless = Keychain.apiKey == nil
    if keyless { setenv("QUILL_API_KEY", "test", 1) }
    defer { if keyless { unsetenv("QUILL_API_KEY") } }
    let note = "lanterns"
    let agent = AnthropicAgent(base: "https://anthropic.quill.test/v1", model: "claude-haiku-5-5")
    await #expect(throws: AgentError.self) {
        try await agent.send("Edit this note: \(note)", file: nil, base: note, links: []) { _ in }
    }
    #expect(Recorder.url?.absoluteString == "https://anthropic.quill.test/v1/messages")
    #expect(Recorder.body.contains("Edit this note: lanterns"))
}
