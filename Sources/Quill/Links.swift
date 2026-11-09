import Foundation

enum Links {
    struct Page: Sendable {
        var url: URL
        var text: String
    }

    static let limit = 14_000
    static let cap = 2_000_000
    static let hops = 5
    static let life: TimeInterval = 3600
    @MainActor static var cache: [URL: (page: Page, at: Date)] = [:]

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 10
        c.timeoutIntervalForResource = 10
        return URLSession(configuration: c)
    }()

    static func found(in texts: [String]) -> [URL] {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        var seen: [URL] = []
        for text in texts {
            for match in detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? [] {
                guard let url = match.url, ["http", "https"].contains(url.scheme ?? ""), !seen.contains(url) else { continue }
                seen.append(url)
            }
        }
        return Array(seen.prefix(4))
    }

    nonisolated static func site(_ url: URL) -> String? {
        guard let host = url.host(percentEncoded: false)?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    static func source(for url: URL) -> URL {
        guard url.host?.hasSuffix("docs.google.com") == true else { return url }
        let parts = url.pathComponents
        guard let d = parts.firstIndex(of: "d"), d + 1 < parts.count, d > 0 else { return url }
        let kind = parts[d - 1]
        let format = kind == "spreadsheets" ? "csv" : "txt"
        guard ["document", "spreadsheets", "presentation"].contains(kind) else { return url }
        return URL(string: "https://docs.google.com/\(kind)/d/\(parts[d + 1])/export?format=\(format)") ?? url
    }

    @MainActor
    static func read(_ urls: [URL], session: URLSession = session) async -> [Page] {
        let hits = urls.compactMap { url in cache[url].flatMap { Date.now.timeIntervalSince($0.at) < life ? $0.page : nil } }
        let fetched = await withTaskGroup(of: Page?.self) { group in
            for url in urls where !hits.contains(where: { $0.url == url }) { group.addTask { await fetch(url, session: session) } }
            var pages: [Page] = []
            for await page in group { if let page { pages.append(page) } }
            return pages
        }
        for page in fetched { cache[page.url] = (page, .now) }
        let pages = hits + fetched
        return urls.compactMap { url in pages.first { $0.url == url } }
    }

    nonisolated static func fetch(_ url: URL, session: URLSession = session) async -> Page? {
        let target = source(for: url)
        guard allowed(target) else { return nil }
        var request = URLRequest(url: target, timeoutInterval: 10)
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await session.bytes(for: request, delegate: Hops()),
              let http = response as? HTTPURLResponse, http.statusCode == 200
        else { return nil }
        var data = Data()
        do {
            for try await byte in bytes {
                data.append(byte)
                if data.count >= cap { break }
            }
        } catch { return nil }
        bytes.task.cancel()
        guard let body = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { return nil }
        let html = (http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("html")
        let text = html ? readable(html: body) : body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > 40, !text.contains("Sign in - Google Accounts") else { return nil }
        return Page(url: url, text: String(text.prefix(limit)))
    }

    final class Hops: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private var count = 0

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? {
            count += 1
            guard count <= Links.hops, let url = request.url, Links.allowed(url) else { return nil }
            return request
        }
    }

    nonisolated static func allowed(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host(percentEncoded: false), !host.isEmpty else { return false }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return false }
        defer { freeaddrinfo(list) }
        return sequence(first: first) { $0.pointee.ai_next }.allSatisfy { node in
            guard let addr = node.pointee.ai_addr else { return false }
            switch Int32(addr.pointee.sa_family) {
            case AF_INET:
                return addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { p in withUnsafeBytes(of: p.pointee.sin_addr) { open(v4: Array($0)) } }
            case AF_INET6:
                return addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { p in withUnsafeBytes(of: p.pointee.sin6_addr) { open(v6: Array($0)) } }
            default:
                return false
            }
        }
    }

    nonisolated static func open(v4 a: [UInt8]) -> Bool {
        switch (a[0], a[1]) {
        case (0, _), (10, _), (127, _), (169, 254), (192, 168), (172, 16...31), (100, 64...127), (224...255, _): false
        default: true
        }
    }

    nonisolated static func open(v6 a: [UInt8]) -> Bool {
        if a[0..<10].allSatisfy({ $0 == 0 }), a[10] == 0xFF, a[11] == 0xFF { return open(v4: Array(a[12...])) }
        if a[0..<15].allSatisfy({ $0 == 0 }) { return false }
        return a[0] & 0xFE != 0xFC && !(a[0] == 0xFE && a[1] & 0xC0 == 0x80) && a[0] != 0xFF
    }

    nonisolated static func readable(html: String) -> String {
        var parts: [String] = []
        if let title = html.firstMatch(of: /(?is)<title[^>]*>(.*?)<\/title>/) { parts.append(decode(String(title.1))) }
        for meta in html.matches(of: /(?i)<meta[^>]+(?:name|property)="(?:description|og:description)"[^>]+content="([^"]*)"/) {
            let line = decode(String(meta.1))
            if !parts.contains(line) { parts.append(line) }
        }
        for block in html.matches(of: /(?is)<script[^>]+application\/ld\+json[^>]*>(.*?)<\/script>/) {
            parts.append(String(block.1).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        var body = html.replacing(/(?is)<(script|style|noscript|svg|head)\b.*?<\/\1>/, with: " ")
        body = body.replacing(/(?i)<\s*(br|\/p|\/div|\/li|\/h[1-6]|\/tr)\s*\/?>/, with: "\n")
        body = body.replacing(/<[^>]+>/, with: " ")
        body = decode(body)
        let lines = body.components(separatedBy: "\n")
            .map { $0.replacing(/[ \t\u{00A0}]+/, with: " ").trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        parts.append(lines.joined(separator: "\n"))
        return parts.joined(separator: "\n\n")
    }

    nonisolated static func decode(_ s: String) -> String {
        var out = s
        for (entity, char) in [("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&nbsp;", " "), ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&ldquo;", "“"), ("&rdquo;", "”"), ("&mdash;", "—"), ("&ndash;", "–")] {
            out = out.replacingOccurrences(of: entity, with: char)
        }
        return out
    }
}
