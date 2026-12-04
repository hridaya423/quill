import Foundation
import QuillCore

func browsable(_ path: String) -> Bool {
    let base = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath().path
    let target = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    guard target.hasPrefix(base + "/") else { return false }
    let parts = target.dropFirst(base.count + 1).split(separator: "/")
    return parts.first?.lowercased() != "library" && !parts.contains { $0.hasPrefix(".") }
}

func located(_ path: String) -> URL {
    let home = URL(fileURLWithPath: NSHomeDirectory())
    if path.hasPrefix("/") { return URL(fileURLWithPath: path) }
    if path == "~" { return home }
    return home.appending(path: path.hasPrefix("~/") ? String(path.dropFirst(2)) : path)
}

struct Tool {
    var name: String
    var description: String
    var parameters: [String: Any]

    static func object(_ properties: [String: Any]) -> [String: Any] {
        ["type": "object", "additionalProperties": false, "required": Array(properties.keys).sorted(), "properties": properties]
    }

    @MainActor static let all: [Tool] = [
        Tool(name: "edit_document",
             description: "Replace exact passages of the open document. Each find is copied exactly from the document and is long enough to be unique. Edits must not overlap. An empty find adds the replace text at the end of the document.",
             parameters: object(["edits": ["type": "array", "items": object(["find": ["type": "string"], "replace": ["type": "string"]])]])),
        Tool(name: "leave_notes",
             description: "Leave margin notes on the document without changing it. Each quote is copied exactly from the document, 3 to 12 words.",
             parameters: object(["notes": ["type": "array", "items": object([
                 "quote": ["type": "string"], "lens": ["type": "string", "enum": lenses], "note": ["type": "string"],
             ])]])),
        Tool(name: "propose_file",
             description: "Propose a new Markdown file, only when the request says you may. The writer sees it and decides whether to save it. relative_path ends in .md and is relative to the note's folder. content is the whole file.",
             parameters: object(["relative_path": ["type": "string"], "content": ["type": "string"]])),
        Tool(name: "list_folder",
             description: "List a folder on the writer's Mac. The path is absolute or relative to their home folder.",
             parameters: object(["path": ["type": "string"]])),
        Tool(name: "read_file",
             description: "Read a text file on the writer's Mac. The path is absolute or relative to their home folder.",
             parameters: object(["path": ["type": "string"]])),
    ]

    static let system = """
    You work inside a text editor. When the writer names a folder or file, call list_folder or read_file first, and read what explains it before you write. \
    Never write about something you haven't read. \
    To change the document, write your short reply, then call edit_document once with every edit. To leave margin notes, call leave_notes once.
    """
}

struct ToolResult {
    var result: String
    var again: Bool
}

@MainActor
final class Toolbox {
    private(set) var doc: String
    private let readable: [URL]
    private let allowNewFiles: Bool
    private let events: @MainActor (AgentEvent) -> Void
    private var open: [Int: (name: String, scanner: ItemScanner, shown: Int)] = [:]

    init(doc: String, readable: [URL], allowNewFiles: Bool = false, events: @escaping @MainActor (AgentEvent) -> Void) {
        self.doc = doc
        self.readable = readable
        self.allowNewFiles = allowNewFiles
        self.events = events
    }

    func start(_ index: Int, _ name: String) {
        open[index] = (name, ItemScanner(), 0)
        switch name {
        case "leave_notes": events(.activity("Reading closely"))
        case "edit_document": events(.activity("Editing"))
        case "propose_file": events(.activity("Drafting a file"))
        default: break
        }
    }

    func feed(_ index: Int, _ chunk: String) {
        guard var tool = open[index] else { return }
        let prefix = tool.scanner.feed(chunk)
        if tool.name == "edit_document", let prefix, let edits = Self.edits(prefix), edits.count > tool.shown, let next = replacing(edits, in: doc) {
            if let last = edits.last, !last.find.isEmpty { events(.focus(last.find)) }
            tool.shown = edits.count
            events(.proposed(next))
        }
        open[index] = tool
    }

    func finish(_ index: Int) -> (name: String, input: String, result: ToolResult)? {
        guard let tool = open.removeValue(forKey: index) else { return nil }
        let raw = tool.scanner.raw
        return (tool.name, raw, run(tool.name, raw, shown: tool.shown))
    }

    private func run(_ name: String, _ raw: String, shown: Int) -> ToolResult {
        let input = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
        switch name {
        case "edit_document":
            guard let edits = Self.edits(raw) else { return ToolResult(result: "The edits were malformed. Send them again.", again: true) }
            guard let next = replacing(edits, in: doc) else {
                return ToolResult(result: "An edit didn't match. Each find must appear exactly once in the document, copied exactly. Try again.", again: true)
            }
            doc = next
            if edits.count > shown { events(.proposed(next)) }
            return ToolResult(result: "Done.", again: false)
        case "leave_notes":
            guard let notes = input["notes"], let data = try? JSONSerialization.data(withJSONObject: notes) else {
                return ToolResult(result: "The notes were malformed. Send them again.", again: true)
            }
            events(.notes(String(decoding: data, as: UTF8.self)))
            return ToolResult(result: "Noted.", again: false)
        case "propose_file":
            guard allowNewFiles else { return ToolResult(result: "Quill isn't taking new files for this request. Put it in your reply instead.", again: true) }
            guard let asked = input["relative_path"] as? String, let content = input["content"] as? String else {
                return ToolResult(result: "The file was malformed. Send it again.", again: true)
            }
            guard let path = safeRelativeMarkdownPath(asked) else {
                return ToolResult(result: "Quill can't take \(asked). Give a relative path to a .md file, with no .. and no hidden folders.", again: true)
            }
            events(.proposedFile(relativePath: path, content: content))
            return ToolResult(result: "Proposed \(path). The writer decides whether to save it.", again: true)
        case "read_file", "list_folder":
            let asked = input["path"] as? String ?? ""
            let url = located(asked)
            events(.activity(activity(name == "read_file" ? "read" : "search", file: url.path, title: nil)))
            guard permits(kind: "read", paths: [url.path], file: nil, readable: readable) else {
                return ToolResult(result: "Quill can't open \(asked). Hidden folders and Library are off limits.", again: true)
            }
            if FileManager.default.fileExists(atPath: url.path) { events(.read(url.path)) }
            return ToolResult(result: name == "read_file" ? Self.read(url) : Self.list(url), again: true)
        default:
            return ToolResult(result: "There is no tool called \(name).", again: true)
        }
    }

    static func read(_ url: URL) -> String {
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) else { return "Nothing exists at \(url.path)." }
        if folder.boolValue { return list(url) }
        let limit = 60_000
        let cap = limit * 4
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "\(url.lastPathComponent) isn't a text file." }
        let data = (try? handle.read(upToCount: cap + 1)) ?? Data()
        try? handle.close()
        guard !data.prefix(4096).contains(0) else { return "\(url.lastPathComponent) isn't a text file." }
        if data.count <= cap {
            guard let text = String(data: data, encoding: .utf8) else { return "\(url.lastPathComponent) isn't a text file." }
            return text.count > limit ? String(text.prefix(limit)) + "\n[cut at \(limit) characters of \(text.count)]" : text
        }
        return String(String(decoding: data.prefix(cap), as: UTF8.self).prefix(limit)) + "\n[cut at \(limit) characters of a larger file]"
    }

    static func list(_ url: URL) -> String {
        let keys: [URLResourceKey] = [.isDirectoryKey]
        guard let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return "No folder exists at \(url.path)."
        }
        let names = items.map { $0.lastPathComponent + (((try? $0.resourceValues(forKeys: Set(keys)))?.isDirectory ?? false) ? "/" : "") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let shown = names.prefix(300).joined(separator: "\n")
        return "\(url.path)\n" + shown + (names.count > 300 ? "\n[and \(names.count - 300) more]" : "")
    }

    static func edits(_ raw: String) -> [(find: String, replace: String)]? {
        guard let input = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              let items = input["edits"] as? [[String: Any]]
        else { return nil }
        let edits = items.compactMap { item -> (find: String, replace: String)? in
            guard let find = item["find"] as? String, let replace = item["replace"] as? String else { return nil }
            return (find, replace)
        }
        return edits.count == items.count ? edits : nil
    }
}
