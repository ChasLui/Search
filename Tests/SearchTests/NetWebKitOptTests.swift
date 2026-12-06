import AppKit
import CryptoKit
import JavaScriptCore
import Network
import WebKit
import XCTest
@testable import Search

private final class CaptiveRaceMockProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) static var handler: ((URLRequest) -> (response: HTTPURLResponse?, data: Data?, delay: TimeInterval, error: Error?))?
    nonisolated(unsafe) static var methodsByURL: [String: String] = [:]

    private var cancelled = false

    static func reset() {
        lock.withLock {
            handler = nil
            methodsByURL.removeAll()
        }
    }

    static func recordedMethod(for url: String) -> String? {
        lock.withLock { methodsByURL[url] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        if let urlString = req.url?.absoluteString, let method = req.httpMethod {
            Self.lock.withLock { Self.methodsByURL[urlString] = method }
        }
        let fn = Self.lock.withLock { Self.handler }
        guard let fn else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let plan = fn(req)
        let deliver = { [weak self] in
            guard let self, !self.cancelled else { return }
            if let error = plan.error {
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }
            if let response = plan.response {
                if (300..<400).contains(response.statusCode),
                   let location = response.value(forHTTPHeaderField: "Location"),
                   let redirectURL = URL(string: location) {
                    self.client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectURL), redirectResponse: response)
                    if !self.cancelled {
                        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                        self.client?.urlProtocolDidFinishLoading(self)
                    }
                    return
                }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
            if let data = plan.data, !data.isEmpty {
                self.client?.urlProtocol(self, didLoad: data)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        if plan.delay > 0 {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + plan.delay, execute: deliver)
        } else {
            deliver()
        }
    }

    override func stopLoading() {
        cancelled = true
    }
}

private final class CustomFiltersHTTPMockProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var handler: ((URLRequest) -> (status: Int, headers: [String: String], body: Data))?

    static func reset() {
        lock.withLock {
            requests.removeAll()
            handler = nil
        }
    }

    static func recordedRequests() -> [URLRequest] {
        lock.withLock { requests }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        Self.lock.withLock { Self.requests.append(req) }
        let fn = Self.lock.withLock { Self.handler }
        guard let fn, let url = req.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let result = fn(req)
        let response = HTTPURLResponse(url: url, statusCode: result.status, httpVersion: "HTTP/1.1", headerFields: result.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !result.body.isEmpty {
            client?.urlProtocol(self, didLoad: result.body)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class NetWebKitOptTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    func testSubresourceTrustCheckIsSkippedUnlessMainHostLoopbackOrExcused() {
        let saved = Dialogs.excused
        defer { Dialogs.excused = saved }
        Dialogs.excused = []

        XCTAssertFalse(Dialogs.needsTrustEvaluation(host: "cdn.example.net", tabHost: "app.example.com"))
        XCTAssertFalse(Dialogs.needsTrustEvaluation(host: "fonts.googleapis.com", tabHost: "app.example.com", webViewHost: "app.example.com"))
        XCTAssertTrue(Dialogs.needsTrustEvaluation(host: "APP.EXAMPLE.COM", tabHost: "app.example.com"))
        XCTAssertTrue(Dialogs.needsTrustEvaluation(host: "redirect.example.org", tabHost: "app.example.com", webViewHost: "redirect.example.org"))
        XCTAssertTrue(Dialogs.needsTrustEvaluation(host: "localhost", tabHost: "app.example.com"))
        XCTAssertTrue(Dialogs.needsTrustEvaluation(host: "127.0.0.1", tabHost: "app.example.com"))
        XCTAssertTrue(Dialogs.needsTrustEvaluation(host: "::1", tabHost: "app.example.com"))

        Dialogs.excused.insert("Sub.Bad.Test|deadbeef")
        XCTAssertTrue(Dialogs.needsTrustEvaluation(host: "sub.bad.test", tabHost: "app.example.com"))
        Dialogs.excused.remove("Sub.Bad.Test|deadbeef")
        XCTAssertFalse(Dialogs.needsTrustEvaluation(host: "sub.bad.test", tabHost: "app.example.com"))
    }

    func testProxyNetworkKeptDeduplicatesConcurrentCreationAndSizesCache() async throws {
        let purpose = "race-test-\(UUID().uuidString)"
        let lock = NSLock()
        nonisolated(unsafe) var makeCount = 0
        nonisolated(unsafe) var sessions: [URLSession] = []

        await withTaskGroup(of: URLSession.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    ProxyNetwork.kept(purpose) {
                        lock.withLock { makeCount += 1 }
                        Thread.sleep(forTimeInterval: 0.02)
                        let config = URLSessionConfiguration.ephemeral
                        ProxyNetwork.stamp(config)
                        return URLSession(configuration: config)
                    }
                }
            }
            for await session in group {
                sessions.append(session)
            }
        }

        XCTAssertEqual(makeCount, 1)
        XCTAssertEqual(sessions.count, 16)
        let first = sessions[0]
        XCTAssertTrue(sessions.allSatisfy { $0 === first })

        XCTAssertGreaterThanOrEqual(ProxyNetwork.sharedCache.memoryCapacity, 16 * 1024 * 1024)
        XCTAssertGreaterThanOrEqual(ProxyNetwork.sharedCache.diskCapacity, 64 * 1024 * 1024)
        XCTAssertTrue(ProxyNetwork.session.configuration.urlCache === ProxyNetwork.sharedCache)
        XCTAssertGreaterThanOrEqual(ProxyNetwork.session.configuration.httpMaximumConnectionsPerHost, 6)

        let cacheURL = URL(string: "https://cache-test.invalid/resource")!
        let req = URLRequest(url: cacheURL)
        let resp = HTTPURLResponse(url: cacheURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Cache-Control": "max-age=60"])!
        ProxyNetwork.sharedCache.storeCachedResponse(CachedURLResponse(response: resp, data: Data(repeating: 0x41, count: 64 * 1024)), for: req)
        try await waitFor { ProxyNetwork.sharedCache.cachedResponse(for: req) != nil }
        ProxyNetwork.clearCache()
        try await waitFor { ProxyNetwork.sharedCache.cachedResponse(for: req) == nil }
    }

    func testCaptivePortalProbeShortCircuitsRedirectAndUsesHeadForSecureLeg() async {
        CaptiveRaceMockProtocol.reset()
        defer { CaptiveRaceMockProtocol.reset() }

        let plainURL = URL(string: "http://captive.test/hotspot-detect.html")!
        let secureURL = URL(string: "https://8.8.8.8/check")!
        let loginURL = URL(string: "http://portal.wifi.test/login")!

        CaptiveRaceMockProtocol.handler = { req in
            if req.url == plainURL {
                let response = HTTPURLResponse(url: plainURL, statusCode: 302, httpVersion: "HTTP/1.1", headerFields: ["Location": loginURL.absoluteString])!
                return (response, nil, 0.01, nil)
            }
            let response = HTTPURLResponse(url: secureURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            return (response, Data("ok".utf8), 5.0, nil)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CaptiveRaceMockProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let start = Date()
        let outcome = await CaptivePortal.probe(plainURL: plainURL, secureURL: secureURL, expected: "success", session: session)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertLessThan(elapsed, 1.0)
        if case .portal(let redirect, let intercepted, _) = outcome {
            XCTAssertEqual(redirect, loginURL)
            XCTAssertFalse(intercepted)
        } else {
            XCTFail("Expected portal redirect outcome")
        }
        XCTAssertEqual(CaptiveRaceMockProtocol.recordedMethod(for: secureURL.absoluteString), "HEAD")
        XCTAssertEqual(CaptiveRaceMockProtocol.recordedMethod(for: plainURL.absoluteString), "GET")
    }

    func testCustomFiltersSkipsRecompileOn304AndSameSHA256AndSendsValidators() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cf-opt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "shield-custom-opt-\(UUID().uuidString)"
        let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }
        let store = try XCTUnwrap(WKContentRuleListStore(url: directory))
        let shield = Shield(store: store, settings: settings)
        let cache = directory.appendingPathComponent("filters")
        let url = try XCTUnwrap(URL(string: "https://example.invalid/easy.txt"))
        settings.set(true, forKey: "shield.custom")
        settings.set([url.absoluteString], forKey: "shield.lists")

        var seenValidators: [CustomFilters.Validator?] = []
        var mode = 0
        var preparations = 0

        let filters = CustomFilters(conditionalFetch: { _, validator in
            seenValidators.append(validator)
            switch mode {
            case 0:
                return .updated(Data("ads-one.js".utf8), etag: "\"v1\"", lastModified: "Mon, 01 Jan 2026 00:00:00 GMT")
            case 1:
                return .notModified(etag: "\"v1\"", lastModified: "Mon, 01 Jan 2026 00:00:00 GMT")
            case 2:
                return .updated(Data("ads-one.js".utf8), etag: "\"v1-dup\"", lastModified: "Tue, 02 Jan 2026 00:00:00 GMT")
            default:
                return .updated(Data("ads-one.js\nads-two.js".utf8), etag: "\"v2\"", lastModified: "Wed, 03 Jan 2026 00:00:00 GMT")
            }
        }, settings: settings, cache: cache, store: store, shield: shield, onPrepare: {
            preparations += 1
        })
        defer { filters.setEnabled(false) }

        filters.updateNow()
        try await waitFor { filters.ruleCount == 1 && !filters.refreshing && !filters.compiling }
        XCTAssertEqual(preparations, 1)
        XCTAssertNil(seenValidators[0])

        mode = 1
        filters.updateNow()
        try await waitFor { !filters.refreshing }
        XCTAssertEqual(seenValidators[1]?.etag, "\"v1\"")
        XCTAssertEqual(seenValidators[1]?.lastModified, "Mon, 01 Jan 2026 00:00:00 GMT")
        XCTAssertEqual(preparations, 1)

        mode = 2
        filters.updateNow()
        try await waitFor { !filters.refreshing }
        XCTAssertEqual(preparations, 1)

        mode = 3
        filters.updateNow()
        try await waitFor { filters.ruleCount == 2 && !filters.refreshing && !filters.compiling }
        XCTAssertEqual(preparations, 2)
        XCTAssertEqual(seenValidators[3]?.etag, "\"v1-dup\"")
    }

    func testCustomFiltersDownloadConditionalHandles304OverURLProtocol() async throws {
        CustomFiltersHTTPMockProtocol.reset()
        let savedProtocols = ProxyNetwork.testProtocols
        ProxyNetwork.testProtocols = [CustomFiltersHTTPMockProtocol.self]
        defer {
            ProxyNetwork.testProtocols = savedProtocols
            CustomFiltersHTTPMockProtocol.reset()
        }

        let url = try XCTUnwrap(URL(string: "https://filters.example.test/list.txt"))
        CustomFiltersHTTPMockProtocol.handler = { req in
            if req.value(forHTTPHeaderField: "If-None-Match") == "\"etag-1\"" {
                return (304, ["ETag": "\"etag-1\"", "Last-Modified": "Mon, 01 Jan 2026 00:00:00 GMT"], Data())
            }
            return (200, ["ETag": "\"etag-1\"", "Last-Modified": "Mon, 01 Jan 2026 00:00:00 GMT"], Data("tracker.js".utf8))
        }

        let first = try await CustomFilters.downloadConditional(url, validator: nil)
        guard case .updated(let body, let etag, let lastModified) = first else {
            return XCTFail("Expected 200 updated outcome")
        }
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "tracker.js")
        XCTAssertEqual(etag, "\"etag-1\"")
        XCTAssertEqual(lastModified, "Mon, 01 Jan 2026 00:00:00 GMT")

        let second = try await CustomFilters.downloadConditional(
            url,
            validator: CustomFilters.Validator(etag: etag, lastModified: lastModified, sha256: nil)
        )
        guard case .notModified(let etag304, let lm304) = second else {
            return XCTFail("Expected 304 notModified outcome")
        }
        XCTAssertEqual(etag304, "\"etag-1\"")
        XCTAssertEqual(lm304, "Mon, 01 Jan 2026 00:00:00 GMT")

        let requests = CustomFiltersHTTPMockProtocol.recordedRequests()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "If-None-Match"), "\"etag-1\"")
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "If-Modified-Since"), "Mon, 01 Jan 2026 00:00:00 GMT")
    }

    func testYouTubeAmbientHostGateAndScrollRelaySingleIPC() throws {
        XCTAssertTrue(YouTubeAmbient.applies(to: "www.youtube.com"))
        XCTAssertTrue(YouTubeAmbient.applies(to: "youtube.com"))
        XCTAssertTrue(YouTubeAmbient.applies(to: "m.youtube.com"))
        XCTAssertFalse(YouTubeAmbient.applies(to: "example.com"))
        XCTAssertFalse(YouTubeAmbient.applies(to: "www.youtube-nocookie.com"))
        XCTAssertFalse(YouTubeAmbient.applies(to: nil))

        let context = try XCTUnwrap(JSContext())
        context.exceptionHandler = { _, error in XCTFail("JS: \(error?.toString() ?? "?")") }
        context.evaluateScript("""
        var posts = [];
        var window = {
          innerHeight: 500,
          scrollY: 120,
          addEventListener: function() {},
          removeEventListener: function() {},
          webkit: { messageHandlers: { \(ScrollRelay.name): { postMessage: function(v) { posts.push(v); } } } }
        };
        var document = { documentElement: { scrollHeight: 2000, scrollTop: 120 }, body: {} };
        function ResizeObserver() { this.observe = function() {}; }
        """)
        context.evaluateScript(ScrollRelay.readingOn)
        context.evaluateScript(ScrollRelay.script)

        let posts = try XCTUnwrap(context.evaluateScript("posts").toArray() as? [[String: Any]])
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts[0]["ready"] as? Bool, true)
        XCTAssertEqual(posts[0]["reading"] as? Bool, true)
        XCTAssertEqual(posts[0]["y"] as? Double, 120)
        XCTAssertEqual(posts[0]["max"] as? Double, 1500)
    }

    func testDNSRetryStopsMonitorWhenIdleAndDNSPrefetchRespectsProxyAndPrivacy() throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let tab = Tab(shy: true, configuration: config)
        let retry = tab.dnsRetry
        retry.sight = { _ in true }
        retry.load = { _ in }

        let url = URL(string: "https://retry-idle.example/")!
        tab.failed(at: url)
        _ = retry.failed(url) { _ in true }
        XCTAssertTrue(DNSRetry.isMonitoringNetwork)

        retry.stop()
        XCTAssertFalse(DNSRetry.isMonitoringNetwork)

        let publicURL = URL(string: "https://GitHub.com/repo")!
        XCTAssertEqual(DNSPrefetch.candidateHost(for: publicURL, isPrivate: false), "github.com")
        XCTAssertNil(DNSPrefetch.candidateHost(for: publicURL, isPrivate: true))
        XCTAssertNil(DNSPrefetch.candidateHost(for: URL(string: "http://127.0.0.1:8080/")!, isPrivate: false))
        XCTAssertNil(DNSPrefetch.candidateHost(for: URL(string: "http://printer.local/")!, isPrivate: false))

        let suite = "dns-prefetch-proxy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let proxy = BrowserProxy(defaults: defaults, password: "", keep: { _ in }, forget: {})
        defer { try? proxy.save(ProxySettingsValue(mode: .system), password: "") }
        try proxy.save(ProxySettingsValue(mode: .socks5, host: "127.0.0.1", port: "1080"), password: "")
        XCTAssertNil(DNSPrefetch.candidateHost(for: publicURL, isPrivate: false))
    }

    func testLoadTurnsImmediateStartsAheadOfFullBackgroundQueue() {
        let prev = Store.settings.integer(forKey: "load.turns")
        Store.settings.set(1, forKey: "load.turns")
        defer { Store.settings.set(prev, forKey: "load.turns") }

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let bg1 = PageView(frame: .zero, configuration: config)
        let bg2 = PageView(frame: .zero, configuration: config)
        let fg = PageView(frame: .zero, configuration: config)

        var bg1Started = false
        var bg2Started = false
        var fgStarted = false

        LoadTurns.shared.start(bg1) { bg1Started = true; return true }
        LoadTurns.shared.start(bg2) { bg2Started = true; return true }
        LoadTurns.shared.start(fg, immediate: true) { fgStarted = true; return true }

        XCTAssertTrue(bg1Started)
        XCTAssertFalse(bg2Started)
        XCTAssertTrue(fgStarted)

        LoadTurns.shared.shown(bg1)
        LoadTurns.shared.shown(bg2)
    }

    func testSavedCookiesMissingMatchesNaiveSentTogether() {
        let names = ["sid", "SIDCC", "pref", "_ga", "auth"]
        let domains = [
            "example.com", ".example.com", "EXAMPLE.COM", "sub.example.com", ".sub.example.com",
            "deep.sub.example.com", "otherexample.com", "com", "api.other.test", ".other.test",
            "a.b.c.d.test", ".c.d.test",
        ]
        let paths = ["/", "/app", "/app/", "/app/v1", "/app/v1/", "/app2", "/admin", "/a/b/c"]

        func make(_ name: String, _ domain: String, _ path: String, _ val: String) -> HTTPCookie? {
            HTTPCookie(properties: [
                .name: name,
                .value: val,
                .domain: domain,
                .path: path,
            ])
        }

        var present: [HTTPCookie] = []
        var back: [HTTPCookie] = []
        var seed = 42
        func next(_ bound: Int) -> Int {
            seed = (seed &* 1103515245 &+ 12345) & 0x7fffffff
            return seed % bound
        }
        for i in 0..<240 {
            if let c = make(names[next(names.count)], domains[next(domains.count)], paths[next(paths.count)], "p\(i)") {
                present.append(c)
            }
        }
        for i in 0..<240 {
            if let c = make(names[next(names.count)], domains[next(domains.count)], paths[next(paths.count)], "b\(i)") {
                back.append(c)
            }
        }

        let fast = SavedCookies.missing(back, from: present)
        let naive = back.filter { b in
            !present.contains { p in p.name == b.name && SavedCookies.sentTogether(p, b) }
        }
        XCTAssertEqual(fast.map(\.value), naive.map(\.value))
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for condition")
    }
}
