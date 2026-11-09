import Foundation
import Testing
@testable import Quill

@Test func googleDocLinksReadThroughTheirTextExport() {
    let doc = URL(string: "https://docs.google.com/document/d/1AbC_xyz/edit?usp=sharing")!
    #expect(Links.source(for: doc).absoluteString == "https://docs.google.com/document/d/1AbC_xyz/export?format=txt")
    let sheet = URL(string: "https://docs.google.com/spreadsheets/d/9Zz/edit#gid=0")!
    #expect(Links.source(for: sheet).absoluteString == "https://docs.google.com/spreadsheets/d/9Zz/export?format=csv")
    let page = URL(string: "https://lu.ma/hack")!
    #expect(Links.source(for: page) == page)
}

@Test func pagesReduceToTheirWords() {
    let html = """
    <html><head><title>Build Night &amp; Demo</title><meta name="description" content="A 24-hour hackathon in SF."><style>p{}</style></head>
    <body><script>var x = 1</script><h1>Rules</h1><p>Teams of up to&nbsp;4.</p><ul><li>Prize: $5k</li></ul></body></html>
    """
    let text = Links.readable(html: html)
    #expect(text.contains("Build Night & Demo"))
    #expect(text.contains("A 24-hour hackathon in SF."))
    #expect(text.contains("Teams of up to 4."))
    #expect(text.contains("Prize: $5k"))
    #expect(!text.contains("var x"))
    #expect(!text.contains("p{}"))
}

@Test func linksAreFoundOncePerNote() {
    let found = Links.found(in: ["see https://lu.ma/hack", "brief: https://lu.ma/hack and https://docs.google.com/document/d/1/edit"])
    #expect(found.map(\.absoluteString) == ["https://lu.ma/hack", "https://docs.google.com/document/d/1/edit"])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["QUILL_NET"] != nil)) func readsALiveEventPage() async throws {
    let page = try #require(await Links.fetch(URL(string: ProcessInfo.processInfo.environment["QUILL_NET"]!)!))
    print("<<<\(page.text.prefix(1500))>>>")
    #expect(page.text.count > 200)
}

final class Stub: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var hits: [String] = []
    static let page = "A page with enough words to count as a real page for the co-writer."

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        Self.hits.append(url.path)
        let parts = url.pathComponents
        if parts.count == 3, parts[1] == "hop", let n = Int(parts[2]) {
            let next = n == 0 ? "/page" : "/hop/\(n - 1)"
            let to = URL(string: next, relativeTo: url)!.absoluteURL
            let moved = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": to.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: to), redirectResponse: moved)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.path == "/home" {
            let to = URL(string: "http://127.0.0.1/page")!
            let moved = HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": to.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: to), redirectResponse: moved)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let body = url.path == "/huge" ? String(repeating: " ", count: 2_100_000) + Self.page : Self.page
        let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
        client?.urlProtocol(self, didReceive: ok, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [Stub.self]
        return URLSession(configuration: c)
    }()
}

@MainActor
@Suite(.serialized)
struct LinkLimitTests {
    let site = "http://93.184.216.34"

    @Test func onlyPublicWebAddressesAreFetched() {
        for refused in ["http://127.0.0.1/", "http://localhost/", "http://10.1.2.3/", "http://172.20.0.1/", "http://192.168.1.1/",
                        "http://169.254.169.254/latest", "http://[::1]/", "http://[fe80::1]/", "http://[fd00::1]/", "http://[::ffff:127.0.0.1]/",
                        "http://0.0.0.0/", "file:///etc/passwd", "ftp://93.184.216.34/"] {
            #expect(!Links.allowed(URL(string: refused)!), "\(refused)")
        }
        #expect(Links.allowed(URL(string: "http://93.184.216.34/")!))
        #expect(Links.allowed(URL(string: "https://[2606:2800:220:1::]/")!))
    }

    @Test func redirectsStopAfterFive() async {
        #expect(await Links.fetch(URL(string: "\(site)/hop/4")!, session: Stub.session)?.text == Stub.page)
        Stub.hits = []
        #expect(await Links.fetch(URL(string: "\(site)/hop/5")!, session: Stub.session) == nil)
        #expect(!Stub.hits.contains("/page"))
    }

    @Test func aRedirectIntoThisMacIsRefused() async {
        Stub.hits = []
        #expect(await Links.fetch(URL(string: "\(site)/home")!, session: Stub.session) == nil)
        #expect(Stub.hits == ["/home"])
    }

    @Test func readingStopsAtTwoMegabytes() async {
        #expect(await Links.fetch(URL(string: "\(site)/huge")!, session: Stub.session) == nil)
        #expect(await Links.fetch(URL(string: "\(site)/page")!, session: Stub.session)?.text == Stub.page)
    }

    @Test func aCachedPageExpiresAfterAnHour() async {
        let url = URL(string: "\(site)/page")!
        Links.cache[url] = (Links.Page(url: url, text: "fresh enough"), Date.now.addingTimeInterval(-60))
        Stub.hits = []
        #expect(await Links.read([url], session: Stub.session).first?.text == "fresh enough")
        #expect(Stub.hits.isEmpty)
        Links.cache[url] = (Links.Page(url: url, text: "stale"), Date.now.addingTimeInterval(-3700))
        #expect(await Links.read([url], session: Stub.session).first?.text == Stub.page)
        #expect(Stub.hits == ["/page"])
        Links.cache[url] = nil
    }

    @Test func theFetchGivesUpAfterTenSeconds() {
        #expect(Links.session.configuration.timeoutIntervalForResource == 10)
    }
}
