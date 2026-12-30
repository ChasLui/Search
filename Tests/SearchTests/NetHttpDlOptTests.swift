import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import WebKit
import XCTest
@testable import Search

@MainActor
final class NetHttpDlOptTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    override func tearDown() async throws {
        ProxyNetwork.testProtocols = []
        MockNetProtocol.reset()
        SiteSearch.forget()
        LiveFolders.clearValidators()
        try await super.tearDown()
    }

    private func makePNG(size: Int = 32) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: size,
            pixelsHigh: size,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    func testDevToolsStreamHashedDownloadsFastAndHashesInline() async throws {
        let payload = Data((0..<(4 << 20)).map { UInt8($0 & 0xFF) })
        let expectedHash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let server = try LocalPageServer([
            "/pkg.zip": .init(type: "application/zip", body: "", bytes: payload),
            "/big-said.zip": .init(type: "application/zip", body: "", bytes: payload),
            "/big-unsaid.zip": .init(type: "application/zip", body: "", withoutLength: true, bytes: payload),
        ])
        defer { server.stop() }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("devtools-opt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let out = scratch.appendingPathComponent("pkg.zip")
        let progressLock = NSLock()
        nonisolated(unsafe) var reported: [Double] = []
        let start = ContinuousClock.now
        let result = try await DevToolsPackages.streamHashed(
            server.url("/pkg.zip"),
            session: session,
            into: out,
            limit: Int64(payload.count),
            progress: { value in
                progressLock.lock()
                reported.append(value)
                progressLock.unlock()
            }
        )
        let elapsed = start.duration(to: .now)
        XCTAssertEqual(result.written, Int64(payload.count))
        XCTAssertEqual(result.sha256, expectedHash)
        XCTAssertEqual(try DevToolsPackages.digest(out), expectedHash)
        XCTAssertLessThan(elapsed, .seconds(5))

        for path in ["/big-said.zip", "/big-unsaid.zip"] {
            let limited = scratch.appendingPathComponent(String(path.dropFirst()))
            do {
                try await DevToolsPackages.stream(server.url(path), session: session, into: limited, limit: 100_000)
                XCTFail("\(path) should fail over limit")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("isn't what the feed lists"))
            }
            let size = (try? limited.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            XCTAssertLessThanOrEqual(size, 100_000)
        }
    }

    func testFaviconsCoalesceInFlightAndIsolateShyAndFastPathDataURI() async throws {
        _ = NSApplication.shared
        let png = try makePNG()
        let inline = try XCTUnwrap(URL(string: "data:image/png;base64," + png.base64EncodedString()))
        let deadSession = URLSession(configuration: .ephemeral)
        defer { deadSession.invalidateAndCancel() }
        let (fastBytes, fastResp) = try await Favicons.readIcon(inline, session: deadSession)
        XCTAssertEqual(fastBytes, png)
        XCTAssertEqual(fastResp.mimeType, "image/png")

        let huge = try XCTUnwrap(URL(string: "data:image/png;base64," + Data(repeating: 1, count: 2_000_001).base64EncodedString()))
        let (hugeBytes, _) = try await Favicons.readIcon(huge, session: deadSession)
        XCTAssertTrue(hugeBytes.isEmpty)

        MockNetProtocol.reset()
        MockNetProtocol.handler = { request in
            Thread.sleep(forTimeInterval: 0.08)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "image/png", "ETag": "\"v1\""]
            )!
            return (response, png)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockNetProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer { mockSession.invalidateAndCancel() }

        let icons = Favicons()
        icons.forgetAll()
        let site = "coalesce-\(UUID().uuidString.lowercased()).example"
        let iconURL = try XCTUnwrap(URL(string: "https://\(site)/shared.png"))

        await withTaskGroup(of: Void.self) { group in
            for i in 0..<10 {
                group.addTask { @MainActor in
                    await icons.download([iconURL], site: site, page: "/p\(i)", dark: false, shy: false, again: false, changed: false, session: mockSession)
                }
            }
        }
        XCTAssertEqual(MockNetProtocol.count(for: iconURL), 1)

        let shySite = "shy-\(UUID().uuidString.lowercased()).example"
        let shyURL = try XCTUnwrap(URL(string: "https://\(shySite)/icon.png"))
        await icons.download([shyURL], site: shySite, page: "/a", dark: false, shy: true, again: false, changed: false, session: mockSession)
        XCTAssertNil(icons.cached(for: URL(string: "https://\(shySite)/a")!, shy: false))
        XCTAssertNotNil(icons.cached(for: URL(string: "https://\(shySite)/a")!, shy: true))
        icons.forgetShy()
        icons.forgetAll()
    }

    func testFaviconsHedgedFallbackAndNegativeCacheAnd304() async throws {
        _ = NSApplication.shared
        let png = try makePNG()
        MockNetProtocol.reset()
        let site = "hedge-\(UUID().uuidString.lowercased()).example"
        let slowURL = try XCTUnwrap(URL(string: "https://\(site)/slow.png"))
        let fastURL = try XCTUnwrap(URL(string: "https://\(site)/fast.png"))
        let missingURL = try XCTUnwrap(URL(string: "https://\(site)/404.png"))

        MockNetProtocol.handler = { request in
            let url = request.url!
            if url == slowURL {
                Thread.sleep(forTimeInterval: 1.5)
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            if url == missingURL {
                let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data())
            }
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"etag-1\"" {
                let resp = HTTPURLResponse(url: url, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"etag-1\""])!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "image/png", "ETag": "\"etag-1\""])!
            return (resp, png)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockNetProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer { mockSession.invalidateAndCancel() }

        let icons = Favicons()
        icons.forgetAll()

        let start = ContinuousClock.now
        await icons.download([slowURL, fastURL], site: site, page: "/h", dark: false, shy: false, again: false, changed: false, session: mockSession)
        let elapsed = start.duration(to: .now)
        XCTAssertLessThan(elapsed, .milliseconds(1200))
        XCTAssertNotNil(icons.cached(for: URL(string: "https://\(site)/h")!))

        await icons.download([missingURL], site: site, page: "/miss", dark: false, shy: false, again: false, changed: false, session: mockSession)
        XCTAssertEqual(MockNetProtocol.count(for: missingURL), 1)
        icons.relook([])
        await icons.download([missingURL], site: site, page: "/miss2", dark: false, shy: false, again: false, changed: false, session: mockSession)
        XCTAssertEqual(MockNetProtocol.count(for: missingURL), 1)

        icons.forgetAll()
    }

    func testEngineSuggesterCacheDedupAndSizeCap() async throws {
        MockNetProtocol.reset()
        let baseURL = URL(string: "https://suggest.example/ac?q=coffee")!
        let oversizedURL = URL(string: "https://suggest.example/ac?q=huge")!
        let hugeJSON = Data(("[\"huge\",[\"" + String(repeating: "a", count: 80_000) + "\"]]").utf8)

        MockNetProtocol.handler = { request in
            let url = request.url!
            if url == oversizedURL {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
                return (resp, hugeJSON)
            }
            let body = Data(#"["coffee",["coffee shop","coffee beans"]]"#.utf8)
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            return (resp, body)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockNetProtocol.self]
        let mockSession = URLSession(configuration: config)
        defer { mockSession.invalidateAndCancel() }

        let suggester = EngineSuggester(session: mockSession)
        let firstExpectation = expectation(description: "first")
        var firstResult: [String] = []
        suggester.ask(baseURL, words: "coffee") { _ in }
        suggester.ask(baseURL, words: "coffee ") { words in
            firstResult = words
            firstExpectation.fulfill()
        }
        await fulfillment(of: [firstExpectation], timeout: 3)
        XCTAssertEqual(firstResult, ["coffee shop", "coffee beans"])
        XCTAssertEqual(MockNetProtocol.count(for: baseURL), 1)
        XCTAssertEqual(suggester.cancelled, 0)

        var cachedResult: [String] = []
        let cacheStart = ContinuousClock.now
        suggester.ask(baseURL, words: "coffee") { words in
            cachedResult = words
        }
        let cacheElapsed = cacheStart.duration(to: .now)
        XCTAssertEqual(cachedResult, ["coffee shop", "coffee beans"])
        XCTAssertEqual(MockNetProtocol.count(for: baseURL), 1)
        XCTAssertLessThan(cacheElapsed, .milliseconds(50))

        suggester.clearCache()
        let afterClear = expectation(description: "afterClear")
        suggester.ask(baseURL, words: "coffee") { _ in afterClear.fulfill() }
        await fulfillment(of: [afterClear], timeout: 3)
        XCTAssertEqual(MockNetProtocol.count(for: baseURL), 2)

        let oversized = try await EngineSuggest.fetchAndParse(url: oversizedURL, words: "huge", session: mockSession)
        XCTAssertNil(oversized)
    }

    func testSiteSearchPooledDedupAndOffMainParsing() async throws {
        SiteSearch.forget()
        MockNetProtocol.reset()
        let host = "os-\(UUID().uuidString.lowercased()).example"
        let pageURL = URL(string: "https://\(host)/")!
        let descURL = URL(string: "https://\(host)/opensearch.xml")!
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OpenSearchDescription xmlns="http://a9.com/-/spec/opensearch/1.1/">
          <ShortName>Example</ShortName>
          <Url type="text/html" template="https://\(host)/search?q={searchTerms}&amp;p={startPage?}"/>
        </OpenSearchDescription>
        """
        MockNetProtocol.handler = { request in
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/opensearchdescription+xml"])!
            return (resp, Data(xml.utf8))
        }
        ProxyNetwork.testProtocols = [MockNetProtocol.self]

        SiteSearch.learn(from: pageURL, description: descURL)
        SiteSearch.learn(from: pageURL, description: descURL)
        let deadline = Date().addingTimeInterval(3)
        while !SiteSearch.learned.contains(where: { $0.host == host }) && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(SiteSearch.learned.contains(where: { $0.host == host && $0.template == "https://\(host)/search?q=%s&p=" }))
        XCTAssertEqual(MockNetProtocol.count(for: descURL), 1)

        SiteSearch.forget()
        XCTAssertFalse(SiteSearch.learned.contains(where: { $0.host == host }))
    }

    func testLiveFoldersConditional304AndProxyAwareSession() async throws {
        MockNetProtocol.reset()
        let feedURL = URL(string: "https://feed-\(UUID().uuidString.lowercased()).example/rss.xml")!
        let rss = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel>
          <title>Perf Blog</title>
          <item><title>Post One</title><link>https://perf.example/1</link></item>
        </channel></rss>
        """
        MockNetProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"feed-v1\"" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"feed-v1\""])!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/rss+xml", "ETag": "\"feed-v1\""])!
            return (resp, Data(rss.utf8))
        }
        ProxyNetwork.testProtocols = [MockNetProtocol.self]

        let first = await Feed.refresh(feedURL, validator: nil)
        guard case .updated(let read, let validator) = first else {
            return XCTFail("expected updated, got \(first)")
        }
        XCTAssertEqual(read.title, "Perf Blog")
        XCTAssertEqual(validator?.etag, "\"feed-v1\"")

        let second = await Feed.refresh(feedURL, validator: validator)
        XCTAssertEqual(second, .notModified)
        XCTAssertEqual(MockNetProtocol.count(for: feedURL), 2)
    }

    func testUpdaterGetConditional304AndStreamingLimit() async throws {
        MockNetProtocol.reset()
        let feedURL = URL(string: "https://updates.example/appcast.json.zip")!
        let bigURL = URL(string: "https://updates.example/big.zip")!
        MockNetProtocol.handler = { request in
            let url = request.url!
            if url == bigURL {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
                return (resp, Data(repeating: 7, count: 200_000))
            }
            if request.value(forHTTPHeaderField: "If-None-Match") == "\"r42\"" {
                let resp = HTTPURLResponse(url: url, statusCode: 304, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"r42\""])!
                return (resp, Data())
            }
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"r42\"", "Last-Modified": "Mon, 01 Jan 2026 00:00:00 GMT"])!
            return (resp, Data("zip-bytes".utf8))
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockNetProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let first = await Updater.get(feedURL, limit: 1024, session: session)
        XCTAssertEqual(first, .data(Data("zip-bytes".utf8), etag: "\"r42\"", lastModified: "Mon, 01 Jan 2026 00:00:00 GMT"))

        let second = await Updater.get(feedURL, limit: 1024, etag: "\"r42\"", session: session)
        XCTAssertEqual(second, .notModified)

        let tooBig = await Updater.get(bigURL, limit: 64 * 1024, session: session)
        XCTAssertEqual(tooBig, .failed)
    }

    func testFetchEntryBatchedPublishAndSingleClaimLstat() throws {
        let entry = FetchEntry(name: "file.bin", request: nil, webView: nil)
        var notifications = 0
        let cancellable = entry.objectWillChange.sink { notifications += 1 }
        defer { cancellable.cancel() }

        let progress = Progress(totalUnitCount: 1000)
        progress.completedUnitCount = 250
        entry.record(progress, trackFile: false)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(entry.completedBytes, 250)
        XCTAssertEqual(entry.totalBytes, 1000)
        XCTAssertEqual(entry.fraction, 0.25)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fetch-lstat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("partial.bin")
        entry.reached(file)
        try Data("part1".utf8).write(to: file)
        progress.completedUnitCount = 500
        entry.record(progress, trackFile: true)
        try Data("part1-more".utf8).write(to: file)
        entry.recordTerminal(progress)
        XCTAssertTrue(entry.partialFileIsOurs)

        try Data("replaced".utf8).write(to: file, options: .atomic)
        XCTAssertFalse(entry.partialFileIsOurs)
    }

    func testImageMenuDataFastPathAndSessionConfiguration() throws {
        let png = try makePNG(size: 8)
        let dataURL = try XCTUnwrap(URL(string: "data:image/png;base64," + png.base64EncodedString()))
        XCTAssertEqual(Browser.decodeDataURL(dataURL, limit: 1_000_000), png)
        XCTAssertNil(Browser.decodeDataURL(dataURL, limit: 4))

        let config = Browser.fetcher(like: .nonPersistent()).configuration
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        XCTAssertEqual(config.timeoutIntervalForResource, 60)
    }

    func testOptInSessionRoutesViaProxyNetworkWithStrictIsolation() {
        ProxyNetwork.testProtocols = [MockNetProtocol.self]
        let config = OptIn.session.configuration
        XCTAssertNil(config.httpCookieStorage)
        XCTAssertNil(config.urlCache)
        XCTAssertFalse(config.httpShouldSetCookies)
        XCTAssertEqual(config.httpCookieAcceptPolicy, .never)
        XCTAssertTrue(config.protocolClasses?.contains(where: { $0 === MockNetProtocol.self }) == true)
    }
}

private final class MockNetProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) private static var counts: [URL: Int] = [:]

    static func reset() {
        lock.lock()
        handler = nil
        counts.removeAll()
        lock.unlock()
    }

    static func count(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return counts[url] ?? 0
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var stopped = false
        nonisolated(unsafe) unowned let proto: MockNetProtocol
        init(_ proto: MockNetProtocol) { self.proto = proto }
    }
    private lazy var state = State(self)

    override func startLoading() {
        let url = request.url!
        let req = request
        Self.lock.lock()
        Self.counts[url, default: 0] += 1
        let activeHandler = Self.handler
        Self.lock.unlock()
        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let state = self.state
        DispatchQueue.global(qos: .utility).async {
            let (response, data) = activeHandler(req)
            state.lock.lock()
            let isStopped = state.stopped
            state.lock.unlock()
            guard !isStopped else { return }
            let proto = state.proto
            proto.client?.urlProtocol(proto, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                proto.client?.urlProtocol(proto, didLoad: data)
            }
            proto.client?.urlProtocolDidFinishLoading(proto)
        }
    }

    override func stopLoading() {
        state.lock.lock()
        state.stopped = true
        state.lock.unlock()
    }
}
