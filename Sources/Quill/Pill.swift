import SwiftUI
import QuillCore

extension Color {
    @MainActor static let ink = Color(nsColor: Theme.ink)
    @MainActor static let soft = Color(nsColor: Theme.soft)
    @MainActor static let faint = Color(nsColor: Theme.faint)
    @MainActor static let accentInk = Color(nsColor: Theme.accent)
    @MainActor static let redInk = Color(nsColor: Theme.red)
}

extension Font {
    static func voice(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        Brand.display(size - 2, weight)
    }
}

let enter = Animation.timingCurve(0.23, 1, 0.32, 1, duration: 0.24)
let morph = Animation.spring(duration: 0.38, bounce: 0.12)

struct Pill: View {
    @Bindable var ws: Workspace
    @Bindable var chrome: Chrome
    @State private var hovering = false
    @State private var pick = 0
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            if shelved {
                ProposalShelf(ws: ws)
                    .transition(.opacity)
            }
            if let key = shown {
                surface
                    .id("pill")
                    .animation(reduceMotion ? nil : morph, value: key)
                    .transition(.asymmetric(insertion: .scale(scale: 0.94, anchor: .bottom).combined(with: .opacity),
                                            removal: .opacity.animation(.easeOut(duration: 0.14))))
            }
        }
        .animation(reduceMotion ? nil : enter, value: shown == nil)
        .animation(reduceMotion ? nil : enter, value: shelved)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, alignment: .bottom)
    }

    private var shelved: Bool { !chrome.brainstorm && !chrome.commanding && !ws.proposals.isEmpty }

    private var aside: Bool { ws.musing != nil && !chrome.brainstorm && ws.phase == .idle }

    private var face: String {
        if chrome.commanding { return "command" }
        if chrome.coach != nil, ws.phase == .idle { return "coach" }
        switch ws.phase {
        case .idle: return aside ? "aside" : pending > 0 ? "review" : !ws.learned.isEmpty ? "learned" : "hint"
        case .listening: return "listening"
        case .thinking, .applying: return "thinking"
        case .said(let s): return "said" + s
        case .done: return pending > 0 ? "review" : "done"
        case .decided(let s): return pending > 0 ? "review" : "decided" + s
        case .failed(let s): return "failed" + s
        }
    }

    private var pending: Int { ws.review.hunks.count }

    private var shown: String? {
        if chrome.commanding { return "command" }
        if chrome.coach != nil, ws.phase == .idle { return "coach" }
        switch ws.phase {
        case .idle: return aside ? "aside" : pending > 0 ? "review\(pending)" : !ws.learned.isEmpty ? "learned" : chrome.hinting && ws.proposals.isEmpty ? "hint" : nil
        case .listening: return "listening"
        case .thinking(let a, _): return "thinking" + a
        case .applying(let n): return "applying\(n)"
        case .said(let s): return "said" + s + "\(pending)"
        case .done(let n): return "done\(n)\(pending)"
        case .decided(let s): return "decided" + s + "\(pending)"
        case .failed(let s): return "failed" + s
        }
    }

    private var surface: some View {
        ZStack {
            content
                .id(face)
                .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.16).delay(reduceMotion ? 0 : 0.07)),
                                        removal: .opacity.animation(.linear(duration: reduceMotion ? 0 : 0.05))))
        }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .glassEffect(.regular, in: .rect(cornerRadius: 22))
            .onHover { hovering = $0 }
    }

    @ViewBuilder
    private var content: some View {
        if chrome.commanding {
            command
        } else if let source = chrome.coach, ws.phase == .idle {
            coach(source)
        } else {
            switch ws.phase {
            case .idle:
                if aside { musing } else if pending > 0 { reviewRow } else if !ws.learned.isEmpty { learned } else { hint }
            case .listening(let text):
                listening(text)
            case .thinking(let activity, let words):
                thinking(activity, words)
            case .applying(let n):
                thinking(n == 1 ? "Writing 1 change" : "Writing \(n) changes", nil)
            case .said(let text):
                said(text)
            case .done(let n):
                if pending > 0 { reviewRow } else { done(n).task(id: shown) { await dismiss(after: 2.4) } }
            case .decided(let summary):
                if pending > 0 {
                    reviewRow
                } else {
                    Text(summary).font(.voice(17)).foregroundStyle(Color.soft).fixedSize()
                        .task(id: shown) { await dismiss(after: 2.4) }
                }
            case .failed(let message):
                failed(message)
            }
        }
    }

    private func coach(_ source: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Try it on \(source). Hold \(chrome.talkKey.label) and say what you'd change, like “make it direct”.")
                .font(.voice(18)).foregroundStyle(Color.ink).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    ws.ask("Make this sentence say what I mean, in my voice.")
                } label: {
                    HStack(spacing: 8) {
                        Text("Make it say what I mean").font(.voice(17, .medium))
                        Text("⌘↩").font(.system(size: 11, weight: .medium)).opacity(0.7)
                    }
                    .foregroundStyle(Color(nsColor: Theme.onAccent))
                    .padding(.horizontal, 16)
                    .frame(height: 34)
                    .background(Capsule().fill(Color.accentInk))
                }
                .buttonStyle(Press())
                .keyboardShortcut(.return, modifiers: .command)
                Text("or press ⌘K to type").font(.system(size: 12)).foregroundStyle(Color.soft)
            }
        }
        .padding(.vertical, 4)
        .frame(width: 400, alignment: .leading)
    }

    private var musing: some View {
        HStack(spacing: 12) {
            Presence()
            Text("Brainstorming").font(.voice(17)).foregroundStyle(Color.ink)
            Rectangle().fill(Color(nsColor: Theme.rule)).frame(width: 1, height: 16)
            Button("Stop") { ws.cancelTurn() }.buttonStyle(.plain).foregroundStyle(Color.soft).help("Stop (⌘.)")
            Button("Show") { chrome.brainstorm = true }.buttonStyle(.plain).foregroundStyle(Color.accentInk).help("Open Brainstorm (⇧⌘B)")
        }
        .font(.system(size: 12.5, weight: .medium))
        .fixedSize()
    }

    private var hint: some View {
        HStack(spacing: 16) {
            HStack(spacing: 6) { Keycap(chrome.talkKey.label); Text("hold to talk") }
            HStack(spacing: 6) { Keycap("⌘K"); Text("type") }
        }
        .font(.system(size: 12))
        .foregroundStyle(Color.soft)
    }

    private var learned: some View {
        HStack(spacing: 12) {
            Circle().fill(Color.accentInk).frame(width: 7, height: 7)
            HStack(spacing: 6) {
                Text("Learned: \(ws.learned[0].components(separatedBy: " Example:")[0])")
                    .font(.voice(17)).foregroundStyle(Color.ink).lineLimit(1).truncationMode(.tail)
                if ws.learned.count > 1 {
                    Text("+\(ws.learned.count - 1) more").font(.system(size: 12)).foregroundStyle(Color.soft).fixedSize()
                }
            }
            .frame(maxWidth: 380, alignment: .leading)
            Rectangle().fill(Color(nsColor: Theme.rule)).frame(width: 1, height: 16)
            Button("Undo") { ws.forgetLearned() }
                .buttonStyle(.plain).foregroundStyle(Color.soft)
                .help("Forget what Quill just learned")
            Button("Open Voice.md") {
                ws.learned = []
                ws.refreshLater()
                ws.open(ws.keeper.url)
            }
            .buttonStyle(.plain).foregroundStyle(Color.accentInk)
            Button { ws.learned = [] } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(Color.soft)
                .help("Dismiss").accessibilityLabel("Dismiss")
        }
        .font(.system(size: 12.5, weight: .medium))
        .fixedSize()
    }

    private var index: Int? {
        ws.review.hunks.firstIndex { $0.id == ws.focusID }
    }

    private var reviewRow: some View {
        HStack(spacing: 14) {
            Text(pending == 1 ? "1 change" : "\(pending) changes")
                .font(.system(size: 14, weight: .medium)).foregroundStyle(Color.ink)
                .contentTransition(.numericText())
            if pending > 1 { HStack(spacing: 0) {
                Button { ws.step(false) } label: { Image(systemName: "chevron.left").frame(width: 22, height: 22).contentShape(Rectangle()) }
                    .help("Previous change (⌘[)").accessibilityLabel("Previous change")
                Text(index.map { "\($0 + 1) of \(pending)" } ?? "")
                    .font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Color.soft)
                    .frame(minWidth: index == nil ? 0 : 40)
                Button { ws.step(true) } label: { Image(systemName: "chevron.right").frame(width: 22, height: 22).contentShape(Rectangle()) }
                    .help("Next change (⌘])").accessibilityLabel("Next change")
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.soft)
            .buttonStyle(.plain) }
            Rectangle().fill(Color(nsColor: Theme.rule)).frame(width: 1, height: 16)
            Button("Revert all") { ws.revert() }
                .buttonStyle(.plain).foregroundStyle(Color.soft)
                .help("Put back every change (⇧⌘⌫)")
            Button { ws.keep() } label: {
                Text("Keep all").foregroundStyle(Color(nsColor: Theme.onAccent))
                    .padding(.horizontal, 11).padding(.vertical, 4)
                    .background(Capsule().fill(Color.accentInk))
            }
            .buttonStyle(Press())
            .help("Keep every change (⇧⌘↩)")
        }
        .font(.system(size: 12.5, weight: .medium))
        .fixedSize()
        .animation(reduceMotion ? nil : morph, value: index)
    }

    private func listening(_ text: String) -> some View {
        HStack(spacing: 12) {
            Waveform(level: ws.level)
            Text(text.isEmpty ? "Listening…" : text)
                .font(.voice(17))
                .foregroundStyle(text.isEmpty ? Color.soft : Color.ink)
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: 440, alignment: .leading)
                .contentTransition(.opacity)
        }
        .fixedSize()
    }

    private func thinking(_ activity: String, _ words: String?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let words {
                Text(words)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.soft)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Presence().alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
                Text(ws.live.isEmpty ? activity : ws.live)
                    .font(.voice(17).italic(ws.live.isEmpty))
                    .foregroundStyle(ws.live.isEmpty ? Color.soft : Color.ink)
                    .lineLimit(3)
                    .truncationMode(.head)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.12), value: ws.live)
            }
        }
        .frame(width: 440, alignment: .leading)
    }

    private func done(_ n: Int) -> some View {
        Text(n == 0 ? "Nothing to change" : n == 1 ? "1 change" : "\(n) changes")
            .font(.voice(17)).foregroundStyle(Color.soft)
            .fixedSize()
    }

    private func failed(_ message: String) -> some View {
        HStack(spacing: 10) {
            Circle().fill(Color.redInk).frame(width: 7, height: 7)
            Text(message).font(.system(size: 13)).foregroundStyle(Color.ink).lineLimit(3).frame(maxWidth: 420, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let action = ws.action {
                Button { ws.act() } label: {
                    HStack(spacing: 6) {
                        Text(action)
                        Text("↩").font(.system(size: 11, weight: .medium)).opacity(0.7)
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentInk)
                .fixedSize()
            }
            Button { ws.phase = .idle } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                .buttonStyle(.plain).foregroundStyle(Color.soft)
                .help("Dismiss (esc)").accessibilityLabel("Dismiss")
        }
    }

    private func said(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Circle().fill(Color.accentInk).frame(width: 7, height: 7).padding(.top, 8)
                Reply(text: text)
                Button { ws.phase = .idle } label: { Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(Color.soft).padding(.top, 5)
                    .opacity(hovering ? 1 : 0.4)
                    .help("Dismiss").accessibilityLabel("Dismiss")
            }
            if !ws.sources.isEmpty { Sources(ws: ws).padding(.leading, 19) }
            if pending > 0 { reviewRow.padding(.leading, 19) }
        }
        .padding(.vertical, 1)
        .task(id: shown) {
            guard !hovering else { return }
            let words = Double(text.split(separator: " ").count)
            await dismiss(after: max(5, min(words, 60) * 0.32 + 2.5))
        }
    }

    private var lines: [Line] {
        ws.current.flatMap { ws.transcript[$0] }.map { Array($0.suffix(3)) } ?? []
    }

    private var command: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !lines.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(lines) { line in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.words).font(.system(size: 12)).foregroundStyle(Color.soft).lineLimit(1)
                            Text((try? AttributedString(markdown: line.reply, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line.reply)).font(.voice(15)).foregroundStyle(line.failed ? Color.redInk : Color.ink)
                                .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(width: 470, alignment: .leading)
                Divider().opacity(0.5)
            }
            if !suggestions.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(suggestions.enumerated()), id: \.element) { i, m in
                        Button { accept(m) } label: {
                            HStack(spacing: 8) {
                                Image(systemName: m.folder ? "folder" : "doc.text")
                                    .font(.system(size: 11)).foregroundStyle(Color.soft).frame(width: 14)
                                Text(m.url.deletingPathExtension().lastPathComponent).font(.voice(15)).foregroundStyle(Color.ink).lineLimit(1)
                                Text((m.insert.trimmingCharacters(in: CharacterSet(charactersIn: " /")) as NSString).deletingLastPathComponent).font(.system(size: 11)).foregroundStyle(Color.soft)
                                    .lineLimit(1).truncationMode(.head)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(i == pick ? Color.accentInk.opacity(0.1) : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    Text("Tab to add · Point Quill at a note or folder").font(.system(size: 10.5)).foregroundStyle(Color.soft).padding(.leading, 8).padding(.top, 3)
                }
                .frame(width: 470, alignment: .leading)
                Divider().opacity(0.5)
            }
            HStack(spacing: 10) {
                Image(systemName: "sparkle").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.accentInk)
                    TextField(chrome.selectedWords > 0 ? "Ask about the selection…" : ws.company.isEmpty ? "Ask Quill to change or check something…" : "Ask \(([ws.spec] + ws.company).map(\.name).joined(separator: ", "))…", text: $chrome.draft)
                    .textFieldStyle(.plain)
                    .font(.voice(18))
                    .foregroundStyle(Color.ink)
                    .focused($focused)
                    .frame(width: 440)
                    .onSubmit {
                        if let m = suggestions[safe: pick] { return accept(m) }
                        chrome.send(false)
                    }
                    .onKeyPress(.upArrow) { suggestions.isEmpty ? step(-1) : move(-1) }
                    .onKeyPress(.downArrow) { suggestions.isEmpty ? step(1) : move(1) }
                    .onKeyPress(.tab) {
                        guard let m = suggestions[safe: pick] else { return .ignored }
                        accept(m)
                        return .handled
                    }
                    .onChange(of: chrome.draft) { pick = 0 }
                    .onExitCommand { chrome.commanding = false }
                if chrome.option {
                    Text("Notes only").font(.system(size: 11, weight: .medium)).foregroundStyle(Color.accentInk).fixedSize()
                        .transition(.opacity)
                }
                Keycap(chrome.option ? "⌥↩" : "↩").opacity(chrome.draft.isEmpty ? 0.4 : 1)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: chrome.option)
            HStack(spacing: 8) {
                Reading(ws: ws, chrome: chrome)
                Spacer(minLength: 0)
                if ws.musing != nil {
                    Text("Brainstorm is still replying. ⌘. stops it.").font(.system(size: 11)).foregroundStyle(Color.soft).lineLimit(1)
                } else {
                    Depth(effort: $ws.effort, subject: "edit")
                }
            }
            .frame(width: 474)
            .padding(.leading, 23)
            .padding(.top, 2)
        }
        .onAppear { focused = true }
    }

    private var suggestions: [Mention] {
        mentionToken(chrome.draft).map { ws.mentions($0) } ?? []
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        pick = (pick + delta + suggestions.count) % suggestions.count
        return .handled
    }

    private func accept(_ m: Mention) {
        guard let token = mentionToken(chrome.draft) else { return }
        chrome.draft = String(chrome.draft.dropLast(token.count)) + m.insert
        pick = 0
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        let history = chrome.history
        guard !history.isEmpty, delta < 0 || chrome.recall != nil else { return .ignored }
        if chrome.recall == nil { chrome.stash = chrome.draft }
        let next = (chrome.recall ?? history.count) + delta
        guard next >= 0 else { return .handled }
        if next >= history.count {
            chrome.recall = nil
            chrome.draft = chrome.stash
        } else {
            chrome.recall = next
            chrome.draft = history[next]
        }
        return .handled
    }

    private func dismiss(after seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
        while hovering, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(300)) }
        guard !Task.isCancelled else { return }
        withAnimation(reduceMotion ? nil : morph) { ws.phase = .idle }
    }
}

struct Reading: View {
    var ws: Workspace
    var chrome: Chrome

    private var place: String {
        switch ws.reads(for: chrome.draft).place {
        case .selection: chrome.selectedWords == 1 ? "The selection · 1 word" : "The selection · \(chrome.selectedWords) words"
        case .paragraph: "This paragraph"
        case .note: "The note"
        }
    }

    var body: some View {
        let links = ws.reads(for: chrome.draft).links.filter { !ws.excluded.contains($0) }
        HStack(spacing: 6) {
            Text(place)
                .foregroundStyle(Color.accentInk)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.accentInk.opacity(0.12)))
                .help("What “this” means in your request")
            ForEach(links, id: \.self) { link in
                HStack(spacing: 4) {
                    Image(systemName: "link").font(.system(size: 9.5, weight: .semibold)).foregroundStyle(Color.soft)
                    Text(Links.site(link) ?? link.absoluteString).lineLimit(1)
                    Button { ws.exclude(link) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(Color.soft)
                    .help("Don't read this link").accessibilityLabel("Don't read \(Links.site(link) ?? "this link")")
                }
                .foregroundStyle(Color.ink)
                .padding(.leading, 7).padding(.trailing, 3)
                .padding(.vertical, 3)
                .background(Capsule().fill(Color.ink.opacity(0.06)))
                .help(link.absoluteString)
            }
            if let scope = ws.scope {
                HStack(spacing: 4) {
                    Image(systemName: "folder").font(.system(size: 9.5, weight: .medium))
                    Text(scope).lineLimit(1).truncationMode(.head)
                }
                .foregroundStyle(Color.soft)
                .padding(.leading, 2)
                .help("The co-writer starts in this folder when you ask about the project")
                .accessibilityLabel("Reads \(scope)")
            }
        }
        .font(.system(size: 11, weight: .medium))
        .frame(maxWidth: 470, alignment: .leading)
        .layoutPriority(1)
    }
}

struct Sources: View {
    var ws: Workspace

    var body: some View {
        let shown = Array(ws.sources.prefix(4))
        HStack(spacing: 6) {
            Text("Read").font(.system(size: 11.5)).foregroundStyle(Color.soft)
            ForEach(shown, id: \.self) { url in
                Button { ws.reveal(url) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: !url.isFileURL ? "link" : (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true ? "folder" : "doc.text").font(.system(size: 10))
                        Text(url.isFileURL ? url.lastPathComponent : Links.site(url) ?? url.absoluteString).lineLimit(1)
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.ink)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.ink.opacity(0.06)))
                    .contentShape(Capsule())
                }
                .buttonStyle(Press())
                .help(url.isFileURL ? url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~") : url.absoluteString)
            }
            if ws.sources.count > shown.count {
                Text("+\(ws.sources.count - shown.count) more").font(.system(size: 11.5)).foregroundStyle(Color.soft)
                    .help(ws.sources.dropFirst(shown.count).map(\.lastPathComponent).joined(separator: ", "))
            }
        }
        .fixedSize()
    }
}

struct Keycap: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .rounded))
            .foregroundStyle(Color.soft)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Color.faint.opacity(0.7), lineWidth: 0.75))
    }
}

struct Waveform: View {
    var level: Float
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        TimelineView(.animation(paused: still)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2.5) {
                ForEach(0..<5, id: \.self) { i in
                    let wobble = still ? 1 : 0.55 + 0.45 * sin(t * 9 + Double(i) * 1.3)
                    Capsule()
                        .fill(Color.accentInk)
                        .frame(width: 3, height: 4 + CGFloat(level) * 16 * wobble)
                }
            }
            .frame(height: 20)
            .animation(.easeOut(duration: 0.08), value: level)
        }
    }
}

struct Reply: View {
    var text: String

    var body: some View {
        Text((try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
            .font(.voice(17))
            .foregroundStyle(Color.ink)
            .lineSpacing(3)
            .textSelection(.enabled)
            .frame(maxWidth: 480, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct Presence: View {
    @Environment(\.accessibilityReduceMotion) private var still
    var body: some View {
        TimelineView(.animation(paused: still)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            Capsule()
                .fill(Color.accentInk)
                .frame(width: 3, height: 14)
                .opacity(still ? 0.8 : 0.7 + 0.3 * sin(t * .pi / 0.8))
        }
        .frame(width: 3, height: 14)
    }
}

struct Press: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
