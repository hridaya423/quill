import AppKit
import SwiftUI
import QuillCore

struct BrainstormMessage: Identifiable, Equatable, Codable {
    enum Role: String, Codable { case writer, assistant }

    var id = UUID()
    var role: Role
    var text: String
    var timestamp = Date.now
    var proposedFiles: [ProposedFile] = []
    var sources: [URL] = []
    var failure: String?
}

enum Threads {
    static var dir: URL { Ledger.dir.appending(path: "brainstorm") }

    static func file(_ note: URL) -> URL { dir.appending(path: "\(Workspace.key(note)).json") }

    static func load(_ note: URL) -> [BrainstormMessage] {
        guard let data = try? Data(contentsOf: file(note)) else { return [] }
        return (try? JSONDecoder().decode([BrainstormMessage].self, from: data)) ?? []
    }

    static func save(_ messages: [BrainstormMessage], for note: URL) {
        guard !messages.isEmpty else {
            try? FileManager.default.removeItem(at: file(note))
            return
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? JSONEncoder().encode(messages).write(to: file(note), options: .atomic)
    }
}

extension Workspace {
    var thread: [BrainstormMessage] { current.flatMap { threads[$0] } ?? [] }

    func history(for note: URL) -> [ChatTurn] {
        (threads[note] ?? [])
            .filter { !$0.text.isEmpty && $0.failure == nil }
            .suffix(16)
            .map { ChatTurn(role: $0.role.rawValue, text: String($0.text.prefix(12_000))) }
    }

    func revise(_ id: UUID, in note: URL, _ change: (inout BrainstormMessage) -> Void) {
        guard let i = threads[note]?.firstIndex(where: { $0.id == id }) else { return }
        change(&threads[note]![i])
    }

    func persistThread(_ note: URL) {
        Threads.save(threads[note] ?? [], for: note)
    }

    func forgetThread(_ note: URL) {
        threads[note] = []
        persistThread(note)
    }

    func moveThread(from old: URL, to new: URL) {
        let messages = threads.removeValue(forKey: old) ?? Threads.load(old)
        threads[new] = messages
        Threads.save([], for: old)
        Threads.save(messages, for: new)
    }

    func clearThread() {
        guard let current else { return }
        if musing != nil { cancelTurn() }
        forgetThread(current)
    }

    func pin(_ urls: [URL]) {
        for url in urls.map(\.standardizedFileURL) where !pinned.contains(where: { $0.path == url.path }) { pinned.append(url) }
    }

    func unpin(_ url: URL) {
        pinned.removeAll { $0 == url }
    }

    func choosePins() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Pin"
        panel.message = "Your co-writer reads pinned files and folders with every request in this window."
        panel.directoryURL = vault
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            self?.pin(panel.urls)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: done) } else { panel.begin(completionHandler: done) }
    }

    func propose(_ asked: String, _ content: String, beside note: URL) {
        guard let relative = safeRelativeMarkdownPath(asked) else { return }
        let folder = note.deletingLastPathComponent().standardizedFileURL.path
        let root = vault.standardizedFileURL.path
        let within = folder.hasPrefix(root + "/") ? String(folder.dropFirst(root.count + 1)) + "/" : ""
        guard let path = safeRelativeMarkdownPath(within + relative) else { return }
        if (try? String(contentsOf: vault.appending(path: path), encoding: .utf8)) == content { return }
        var file = ProposedFile(relativePath: path, content: content)
        if let i = proposals.firstIndex(where: { $0.relativePath == path }) {
            file.id = proposals[i].id
            proposals[i] = file
        } else {
            proposals.append(file)
        }
        guard let musing else { return }
        revise(musing, in: note) { message in
            message.proposedFiles.removeAll { $0.relativePath == path }
            message.proposedFiles.append(file)
        }
    }

    func collect(from room: URL, working file: URL, note: URL) {
        let walker = FileManager.default.enumerator(at: room, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles])
        var found: [URL] = []
        while let url = walker?.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values?.isRegularFile == true, (values?.fileSize ?? 0) <= 1_000_000, url.pathExtension.lowercased() == "md" else { continue }
            found.append(url)
        }
        let base = file.deletingLastPathComponent().resolvingSymlinksInPath().path
        for url in found.sorted(by: { $0.path < $1.path }) {
            guard !same(url.path, file), staged(url.path, beside: file) != nil,
                  let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(base + "/") else { continue }
            propose(String(path.dropFirst(base.count + 1)), content, beside: note)
        }
    }

    @discardableResult
    func create(_ proposal: ProposedFile) -> Bool {
        let fm = FileManager.default
        guard let path = safeRelativeMarkdownPath(proposal.relativePath) else {
            fail("Quill won't write \(proposal.relativePath). It isn't a Markdown file inside this folder.")
            return false
        }
        let target = vault.appending(path: path).standardizedFileURL
        let folder = target.deletingLastPathComponent()
        var existing = folder
        while !fm.fileExists(atPath: existing.path), existing.path != "/" { existing.deleteLastPathComponent() }
        guard inside(existing.path, vault) else {
            fail("Quill won't write \(path). It leads outside this folder.")
            return false
        }
        let draft = folder.appending(path: ".quill-new-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: draft) }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try proposal.content.write(to: draft, atomically: false, encoding: .utf8)
            try fm.moveItem(at: draft, to: target)
        } catch {
            fail(fm.fileExists(atPath: target.path) ? "There's already a file at \(path), so Quill left it alone." : "Quill couldn't create \(path).")
            return false
        }
        proposals.removeAll { $0.id == proposal.id }
        notes.removeAll { $0.url.standardizedFileURL == target }
        notes.insert(Note(url: vault.appending(path: path), modified: .now), at: 0)
        Embeds.noticed([target.path], root: vault)
        refreshLater()
        if !busy { phase = .decided("Created \(path)") }
        Ledger.event("file-created", detail: path)
        return true
    }

    func dismiss(_ proposal: ProposedFile) {
        proposals.removeAll { $0.id == proposal.id }
        Ledger.event("file-dismissed", detail: proposal.relativePath)
    }
}

struct Depth: View {
    @Binding var effort: Effort
    var subject: String

    var body: some View {
        HStack(spacing: 1) {
            ForEach(Effort.allCases, id: \.self) { value in
                let on = effort == value
                Button { effort = value } label: {
                    Text(value.label)
                        .font(.system(size: 11, weight: on ? .semibold : .medium))
                        .foregroundStyle(on ? Color.ink : Color.soft)
                        .padding(.horizontal, 9)
                        .frame(height: 20)
                        .background(Capsule(style: .circular).fill(on ? Color(nsColor: Theme.paper) : .clear))
                        .overlay(Capsule(style: .circular).strokeBorder(on ? Color.rule : .clear, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(value.label) \(subject)")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Capsule().fill(Color.ink.opacity(0.06)))
        .fixedSize()
        .help("Fast answers sooner. Deep thinks longer.")
    }
}

struct Rendered: View {
    var text: String

    var body: some View {
        let blocks = markdownBlocks(text)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { i, block in
                view(block).padding(.top, i == 0 ? 0 : gap(blocks[i - 1], block))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") ? .systemAction : .discarded
        })
    }

    private func gap(_ before: MarkdownBlock, _ block: MarkdownBlock) -> CGFloat {
        if case .item = before, case .item = block { return 5 }
        if case .heading = block { return 15 }
        if case .heading = before { return 7 }
        return 10
    }

    private func inline(_ source: String) -> AttributedString {
        (try? AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(source)
    }

    private func line(_ source: String) -> some View {
        Text(inline(source))
            .font(.system(size: 13))
            .lineSpacing(3)
            .foregroundStyle(Color.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func view(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let title):
            Text(inline(title))
                .font(Brand.display(level == 1 ? 16.5 : level == 2 ? 14.5 : 13, .semibold))
                .foregroundStyle(Color.ink)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        case .paragraph(let body):
            line(body)
        case .item(let depth, let marker, let body):
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Text(marker).font(.system(size: 12.5).monospacedDigit()).foregroundStyle(Color.soft).frame(minWidth: 12, alignment: .trailing)
                line(body)
            }
            .padding(.leading, CGFloat(min(depth, 4)) * 15)
        case .quote(let body):
            Text(inline(body))
                .font(.system(size: 13))
                .lineSpacing(3)
                .foregroundStyle(Color.soft)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 11)
                .overlay(alignment: .leading) { Capsule().fill(Color.accentInk.opacity(0.45)).frame(width: 2) }
        case .code(let language, let body):
            VStack(alignment: .leading, spacing: 6) {
                if !language.isEmpty { Text(language).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Color.soft) }
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(body)
                        .font(.system(size: 11.5, design: .monospaced))
                        .lineSpacing(3)
                        .foregroundStyle(Color.ink)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: Theme.paper)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.rule, lineWidth: 1))
        case .table(let header, let rows):
            Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                        Text(inline(cell)).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.ink)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Rectangle().fill(Color.rule).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            Text(inline(cell)).font(.system(size: 12)).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        case .rule:
            Rectangle().fill(Color.rule).frame(height: 1)
        }
    }
}

struct ProposalCard: View {
    var ws: Workspace
    var file: ProposedFile
    @State private var open = false

    var body: some View {
        let url = URL(fileURLWithPath: file.relativePath)
        let folder = (file.relativePath as NSString).deletingLastPathComponent
        let lines = file.content.trimmingCharacters(in: .newlines).components(separatedBy: "\n")
        let glimpse = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.prefix(3).joined(separator: "\n")
        VStack(alignment: .leading, spacing: 9) {
            Button { open.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.badge.plus").font(.system(size: 12.5)).foregroundStyle(Color.accentInk)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(url.lastPathComponent).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Color.ink).lineLimit(1)
                        Text(folder.isEmpty ? "New file in \(ws.title)" : "New file in \(folder)")
                            .font(.system(size: 11)).foregroundStyle(Color.soft).lineLimit(1).truncationMode(.head)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.soft)
                        .rotationEffect(.degrees(open ? 180 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "Hide the preview" : "Show the whole file")
            .accessibilityLabel("\(file.relativePath), \(open ? "hide" : "show") preview")
            Text(open ? String(file.content.prefix(4000)) : glimpse)
                .font(.system(size: 11, design: .monospaced))
                .lineSpacing(2)
                .foregroundStyle(Color.soft)
                .lineLimit(open ? 14 : 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color(nsColor: Theme.paper)))
            HStack(spacing: 12) {
                Button { ws.create(file) } label: {
                    Text("Create file")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color(nsColor: Theme.onAccent))
                        .padding(.horizontal, 11)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.accentInk))
                }
                .buttonStyle(Press())
                Button("Dismiss") { ws.dismiss(file) }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.soft)
                Spacer(minLength: 0)
                Text(lines.count == 1 ? "1 line" : "\(lines.count) lines").font(.system(size: 11).monospacedDigit()).foregroundStyle(Color.soft)
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.sheet))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).strokeBorder(Color.rule, lineWidth: 1))
    }
}

struct ProposalShelf: View {
    var ws: Workspace

    var body: some View {
        if let first = ws.proposals.first {
            VStack(alignment: .leading, spacing: 8) {
                ProposalCard(ws: ws, file: first).id(first.id)
                if ws.proposals.count > 1 {
                    Text(ws.proposals.count == 2 ? "1 more proposed file" : "\(ws.proposals.count - 1) more proposed files")
                        .font(.system(size: 11)).foregroundStyle(Color.soft).padding(.leading, 4)
                }
            }
            .padding(8)
            .frame(width: 440)
            .glassEffect(.regular, in: .rect(cornerRadius: 18))
        }
    }
}

struct BrainstormDrawer: View {
    @Bindable var ws: Workspace
    @Bindable var chrome: Chrome
    @FocusState private var focused: Bool

    private var title: String { ws.current?.deletingPathExtension().lastPathComponent ?? "" }

    var body: some View {
        VStack(spacing: 0) {
            header
            pins
            Rectangle().fill(Color.rule).frame(height: 1)
            conversation
            composer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.sheet)
        .onChange(of: focused) { _, on in chrome.composing = on }
        .task(id: chrome.brainstorm) {
            guard chrome.brainstorm else {
                focused = false
                chrome.composing = false
                return
            }
            try? await Task.sleep(for: .milliseconds(120))
            if !Task.isCancelled { focused = true }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Brainstorm").font(Brand.display(14)).foregroundStyle(Color.ink)
                Text(ws.current == nil ? "No note open" : "Alongside \(title)")
                    .font(.system(size: 11)).foregroundStyle(Color.soft).lineLimit(1).truncationMode(.middle)
            }
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            if !ws.thread.isEmpty {
                Button("Clear thread") { ws.clearThread() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.soft)
                    .help("Forget this note's conversation")
            }
            Button { chrome.brainstorm = false } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 20, height: 20).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.soft)
            .help("Close Brainstorm (⇧⌘B)")
            .accessibilityLabel("Close Brainstorm")
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 10)
    }

    private var pins: some View {
        Flow(gap: 5, leading: 28, centered: false) {
            ForEach(ws.pinned, id: \.self) { url in
                HStack(spacing: 4) {
                    Image(systemName: url.hasDirectoryPath || (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? "folder" : "doc.text")
                        .font(.system(size: 10)).foregroundStyle(Color.soft)
                    Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160).fixedSize()
                    Button { ws.unpin(url) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.soft)
                    .help("Unpin").accessibilityLabel("Unpin \(url.lastPathComponent)")
                }
                .foregroundStyle(Color.ink)
                .padding(.leading, 8).padding(.trailing, 4)
                .frame(height: 22)
                .background(Capsule().fill(Color.ink.opacity(0.06)))
                .help(url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
            }
            Button { ws.choosePins() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus").font(.system(size: 9, weight: .bold))
                    Text("Pin…")
                }
                .foregroundStyle(Color.accentInk)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .overlay(Capsule(style: .circular).strokeBorder(Color.rule, lineWidth: 1))
                .contentShape(Capsule())
            }
            .buttonStyle(Press())
            .help("Pin files or folders your co-writer should keep in mind")
        }
        .font(.system(size: 11, weight: .medium))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 15)
        .padding(.bottom, 9)
    }

    private var conversation: some View {
        ScrollViewReader { scroll in
            messages
                .onChange(of: [ws.proposals.count, ws.thread.count]) {
                    Task { scroll.scrollTo("end", anchor: .bottom) }
                }
        }
    }

    private var messages: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if ws.thread.isEmpty, ws.proposals.isEmpty { empty }
                ForEach(ws.thread) { message in
                    if message.role == .writer { asked(message) } else { answered(message) }
                }
                if !ws.proposals.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        Text(ws.proposals.count == 1 ? "Proposed file" : "Proposed files")
                            .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Color.soft)
                        ForEach(ws.proposals) { ProposalCard(ws: ws, file: $0) }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            Color.clear.frame(height: 0).id("end")
        }
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .defaultScrollAnchor(.top, for: .alignment)
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 10) {
            QuillMark(ink: Color.accentInk.opacity(0.3)).frame(height: 34)
            Text("Think it through first").font(Brand.display(15)).foregroundStyle(Color.ink)
            Text("Plan, compare options, and argue it out here. When an idea settles, apply it to the note and review the changes.")
                .font(.system(size: 12.5)).foregroundStyle(Color.soft).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 24)
    }

    private func asked(_ message: BrainstormMessage) -> some View {
        Text(message.text)
            .font(.system(size: 13))
            .lineSpacing(2)
            .foregroundStyle(Color.ink)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color(nsColor: Theme.mark)))
            .padding(.leading, 36)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .help(message.timestamp.formatted(date: .abbreviated, time: .shortened))
    }

    private func answered(_ message: BrainstormMessage) -> some View {
        let streaming = ws.musing == message.id
        return VStack(alignment: .leading, spacing: 10) {
            if !message.text.isEmpty { Rendered(text: message.text) }
            if streaming {
                HStack(spacing: 8) {
                    Presence()
                    Text(ws.activity).font(.system(size: 12).italic()).foregroundStyle(Color.soft).lineLimit(1)
                }
            }
            if let failure = message.failure {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(Color.redInk).frame(width: 6, height: 6)
                    Text(failure).font(.system(size: 12.5)).foregroundStyle(Color.ink).fixedSize(horizontal: false, vertical: true)
                }
                if message.id == ws.thread.last?.id, let action = ws.action {
                    Button(action) { ws.act() }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentInk)
                }
            }
            if !message.proposedFiles.isEmpty {
                Label(message.proposedFiles.map(\.relativePath).joined(separator: ", "), systemImage: "doc.badge.plus")
                    .font(.system(size: 11)).foregroundStyle(Color.soft).lineLimit(2)
            }
            if !message.sources.isEmpty {
                Flow(gap: 5, leading: 26, centered: false) {
                    ForEach(message.sources.prefix(6), id: \.self) { url in
                        Button { ws.reveal(url) } label: {
                            Text(url.isFileURL ? url.lastPathComponent : Links.site(url) ?? url.absoluteString)
                                .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.soft).lineLimit(1)
                                .padding(.horizontal, 8).frame(height: 21)
                                .background(Capsule().fill(Color.ink.opacity(0.06)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(Press())
                        .help("Read for this reply")
                    }
                }
            }
            if !streaming, message.failure == nil, !message.text.isEmpty {
                Button {
                    focused = false
                    chrome.composing = false
                    ws.applyBrainstorm(message.text)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "text.insert").font(.system(size: 10.5, weight: .semibold))
                        Text("Apply to note")
                    }
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentInk)
                    .padding(.horizontal, 11)
                    .frame(height: 25)
                    .background(Capsule(style: .circular).fill(Color(nsColor: Theme.paper)))
                    .overlay(Capsule(style: .circular).strokeBorder(Color.rule, lineWidth: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(Press())
                .disabled(ws.busy)
                .opacity(ws.busy ? 0.45 : 1)
                .help("Work this reply into the note as changes you keep or revert")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var composer: some View {
        let blank = chrome.thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            TextField(ws.thread.isEmpty ? "What are you working out?" : "Reply…", text: $chrome.thought, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Color.ink)
                .lineLimit(1...7)
                .focused($focused)
                .onSubmit(send)
            HStack(spacing: 8) {
                Depth(effort: $ws.brainstormEffort, subject: "brainstorm")
                Spacer(minLength: 4)
                if ws.musing != nil {
                    Button { ws.cancelTurn() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill").font(.system(size: 9))
                            Text("Stop")
                            Text("⌘.").opacity(0.6)
                        }
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background(Capsule().fill(Color.ink.opacity(0.07)))
                    }
                    .buttonStyle(Press())
                } else {
                    Button(action: send) {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(Color(nsColor: Theme.onAccent))
                            .frame(width: 24, height: 24)
                            .background(Circle().fill(Color.accentInk))
                    }
                    .buttonStyle(Press())
                    .disabled(blank || ws.busy || ws.current == nil)
                    .opacity(blank || ws.busy || ws.current == nil ? 0.4 : 1)
                    .help("Send (↩)")
                    .accessibilityLabel("Send")
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: Theme.paper)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(focused ? Color.accentInk.opacity(0.55) : Color.rule, lineWidth: 1))
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 12)
    }

    private func send() {
        let words = chrome.thought.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !ws.busy, ws.current != nil else { return }
        if ws.available(ws.spec) != false { chrome.thought = "" }
        ws.brainstorm(words)
        focused = true
    }
}
