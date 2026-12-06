import AppKit
import Combine
import Darwin
import Foundation
import QuartzCore
import WebKit
import XCTest
@testable import Search

/// Deterministic local-loopback network & transport performance benchmarks.
///
/// Gated on `NET_SPEED_OUT=<path.json>`: skipped in <5 ms during normal CI runs
/// (`python3 Tests/run-ci-tests.py`), and executed in Release mode
/// (`swift test -c release --filter NetworkSpeedBenchTests`) to capture
/// before/after latency, throughput, MainActor run-loop stall (`LoopClock`),
/// and exact server wire counters (`tcpAccepts`, `httpRequests`, `bytesSent`,
/// `status304Count`).
///
/// Notes on private entrypoints at baseline `3e12eb54`:
/// - `CaptivePortal.probe()` and `CaptivePortal.leg(_:expecting:)` are `private`
///   and hardcode `https://8.8.8.8/` and `http://captive.apple.com/hotspot-detect.html`
///   without `ProxyNetwork.stamp`, so a deterministic loopback short-circuit
///   benchmark is deferred until Slice 1 exposes an internal probe seam.
/// - `ExtensionSocket.Connection` requires a `WKWebExtension.MessagePort` (no
///   public test initializer), so `testExtensionSocketBurst` exercises
///   `ExtensionSocket.configuration` + `URLSessionWebSocketTask` on `.main`
///   (mirroring `ExtensionSocket.swift:30`) against `LocalNetBenchServer`'s
///   RFC 6455 `/ws` endpoint.
@MainActor
final class NetworkSpeedBenchTests: XCTestCase {
    private static var results: [String: [String: Double]] = [:]

    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    override class func tearDown() {
        flushResults()
        super.tearDown()
    }

    override func setUp() async throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["NET_SPEED_OUT"] == nil, "NET_SPEED_OUT not set")
        try await super.setUp()
    }

    // MARK: - Helpers

    private static func flushResults() {
        guard let out = ProcessInfo.processInfo.environment["NET_SPEED_OUT"], !results.isEmpty else { return }
        let url = URL(fileURLWithPath: out)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var merged: [String: [String: Double]] = [:]
        if let existing = try? Data(contentsOf: url),
           let decoded = try? JSONSerialization.jsonObject(with: existing) as? [String: [String: Double]] {
            merged = decoded
        }
        for (key, value) in results {
            merged[key] = value
        }
        if let data = try? JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func record(_ name: String, _ metrics: [String: Double]) {
        Self.results[name] = metrics
        Self.flushResults()
        let summary = metrics.keys.sorted().map { k in
            String(format: "%@=%.2f", k, metrics[k] ?? 0)
        }.joined(separator: " ")
        print("[NET_BENCH] \(name): \(summary)")
    }

    private func stats(_ samplesMs: [Double]) -> [String: Double] {
        guard !samplesMs.isEmpty else { return ["samples": 0] }
        let sorted = samplesMs.sorted()
        func pct(_ q: Double) -> Double {
            sorted[min(sorted.count - 1, Int(q * Double(sorted.count)))]
        }
        return [
            "samples": Double(sorted.count),
            "p50Ms": pct(0.50),
            "p95Ms": pct(0.95),
            "minMs": sorted.first ?? 0,
            "maxMs": sorted.last ?? 0,
            "totalMs": sorted.reduce(0, +),
        ]
    }

    private func waitUntil(
        timeoutSeconds: Double = 10,
        pollMs: UInt64 = 5,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = CACurrentMediaTime() + timeoutSeconds
        while !condition() {
            if CACurrentMediaTime() >= deadline {
                XCTFail("Timed out waiting for benchmark condition after \(timeoutSeconds)s")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(pollMs))
        }
    }

    // MARK: - (a) DevToolsPackages.stream throughput

    /// Measures `DevToolsPackages.stream(_:session:into:limit:)` streaming a
    /// 16 MiB binary payload over zero-delay loopback. At `3e12eb54` this hits
    /// Foundation's byte-by-byte `URLSession.AsyncBytes` loop.
    func testDevToolsDownloadThroughput() async throws {
        let payloadSize = 16 * 1024 * 1024
        let payload = LocalNetBenchServer.deterministicBytes(payloadSize)
        let server = try LocalNetBenchServer(routes: [
            "/pkg.zip": .binary(.init(
                contentType: "application/zip",
                payload: payload,
                chunkSize: 64 * 1024
            )),
        ])
        defer { server.stop() }

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("netbench-devtools-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let targetURL = server.url("/pkg.zip")
        let limit = Int64(payloadSize * 2)

        // Warmup
        let warmFile = tmpDir.appendingPathComponent("warm.zip")
        try await DevToolsPackages.stream(targetURL, session: session, into: warmFile, limit: limit)
        try? FileManager.default.removeItem(at: warmFile)
        server.resetMetrics()

        var samples: [Double] = []
        for i in 0..<3 {
            let file = tmpDir.appendingPathComponent("run-\(i).zip")
            defer { try? FileManager.default.removeItem(at: file) }
            let start = CACurrentMediaTime()
            try await DevToolsPackages.stream(targetURL, session: session, into: file, limit: limit)
            let elapsedMs = (CACurrentMediaTime() - start) * 1000
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            XCTAssertEqual(size, payloadSize)
            samples.append(elapsedMs)
        }

        let m = server.metrics
        var out = stats(samples)
        let p50Sec = max(0.0001, (out["p50Ms"] ?? 1) / 1000.0)
        out["payloadBytes"] = Double(payloadSize)
        out["throughputMBps"] = (Double(payloadSize) / (1024.0 * 1024.0)) / p50Sec
        out["tcpAccepts"] = Double(m.tcpAccepts)
        out["httpRequests"] = Double(m.httpRequests)
        out["bytesSent"] = Double(m.bytesSent)
        record("devtools.stream.16mb", out)
    }

    // MARK: - (b) Favicons data: URI, burst coalescing & repeat 404

    /// Measures:
    /// 1. `Favicons.readIcon` on `data:image/png;base64,...` URIs (currently routed through `URLSessionDataTask`).
    /// 2. 16 concurrent `Favicons.shared.download` calls for distinct pages sharing one `/favicon.ico` URL.
    /// 3. 10 repeated `Favicons.shared.download` calls for a 404 icon across distinct pages.
    func testIconsCoalescingAndDataURI() async throws {
        Favicons.shared.forgetAll()
        defer { Favicons.shared.forgetAll() }

        let png = LocalNetBenchServer.minimalPNG
        let dataURL = try XCTUnwrap(URL(string: "data:image/png;base64,\(png.base64EncodedString())"))

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        // 1. data: URI readIcon throughput
        _ = try await Favicons.readIcon(dataURL, session: session)
        let dataCount = 100
        let dataStart = CACurrentMediaTime()
        for _ in 0..<dataCount {
            let (bytes, _) = try await Favicons.readIcon(dataURL, session: session)
            XCTAssertEqual(bytes.count, png.count)
        }
        let dataTotalMs = (CACurrentMediaTime() - dataStart) * 1000
        record("icons.dataURI", [
            "calls": Double(dataCount),
            "totalMs": dataTotalMs,
            "usPerCall": (dataTotalMs * 1000.0) / Double(dataCount),
        ])

        // 2. Concurrent burst coalescing (16 distinct pages sharing the exact same icon URL)
        let server = try LocalNetBenchServer(
            routes: [
                "/favicon.ico": .fixed(.init(
                    contentType: "image/png",
                    body: png,
                    etag: "\"icon-v1\"",
                    lastModified: "Mon, 01 Dec 2025 12:00:00 GMT"
                )),
                "/missing.ico": .fixed(.init(
                    status: "404 Not Found",
                    contentType: "text/plain",
                    body: Data("no icon".utf8)
                )),
            ],
            responseDelayMs: 15
        )
        defer { server.stop() }

        var burstSamples: [Double] = []
        var totalBurstRequests = 0
        for run in 0..<3 {
            Favicons.shared.forgetAll()
            server.resetMetrics()
            let iconURL = server.url("/favicon.ico?run=\(run)")
            // Server matches on request.path ("/favicon.ico"), while query isolates disk ident per run.
            let site = "bench-burst-\(run).example"
            let start = CACurrentMediaTime()
            await withTaskGroup(of: Void.self) { group in
                for tab in 0..<16 {
                    group.addTask { @MainActor in
                        await Favicons.shared.download(
                            [iconURL],
                            site: site,
                            page: "/page-\(tab)",
                            dark: false,
                            shy: false,
                            again: false
                        )
                    }
                }
            }
            burstSamples.append((CACurrentMediaTime() - start) * 1000)
            totalBurstRequests += server.metrics.httpRequests
        }
        var burstOut = stats(burstSamples)
        burstOut["concurrentTabs"] = 16
        burstOut["httpRequestsPerBurst"] = Double(totalBurstRequests) / 3.0
        burstOut["httpRequestsTotal"] = Double(totalBurstRequests)
        record("icons.burstCoalescing", burstOut)

        // 3. Repeated 404 negative cache
        Favicons.shared.forgetAll()
        server.resetMetrics()
        let missingURL = server.url("/missing.ico")
        let missStart = CACurrentMediaTime()
        for i in 0..<10 {
            await Favicons.shared.download(
                [missingURL],
                site: "bench-404-\(i).example",
                page: "/p\(i)",
                dark: false,
                shy: false,
                again: false
            )
        }
        let missTotalMs = (CACurrentMediaTime() - missStart) * 1000
        record("icons.repeat404", [
            "attempts": 10,
            "totalMs": missTotalMs,
            "httpRequests": Double(server.metrics.httpRequests),
        ])
    }

    // MARK: - (c) EngineSuggest cache, dedup & parse

    /// Measures `EngineSuggester.ask` typing/backspace replay against loopback
    /// OpenSearch JSON + pure `EngineSuggest.parse` microbenchmark.
    func testEngineSuggestCacheAndDedup() async throws {
        let server = try LocalNetBenchServer(
            routes: [
                "/suggest": .dynamic { req in
                    let q = req.query["q"] ?? ""
                    let payload = "[\"\(q)\",[\"\(q) 1\",\"\(q) 2\",\"\(q) 3\",\"\(q) 4\",\"\(q) 5\",\"\(q) 6\"]]"
                    return .init(
                        contentType: "application/json",
                        body: Data(payload.utf8)
                    )
                },
            ],
            acceptDelayMs: 15,
            responseDelayMs: 15
        )
        defer { server.stop() }

        let template = server.url("/suggest?q={searchTerms}").absoluteString
        let queries = ["coffee", "coffe", "coffee", "coffe", "coffee"]
        let suggester = EngineSuggester()
        defer { suggester.stop() }

        func askOnce(_ term: String) async throws -> [String] {
            let url = try XCTUnwrap(EngineSuggest.url(for: term, engine: .google, test: template))
            return await withCheckedContinuation { continuation in
                suggester.ask(url, words: term) { words in
                    continuation.resume(returning: words)
                }
            }
        }

        // Warmup one request to establish pool
        let warm = try await askOnce("warm")
        XCTAssertEqual(warm.count, 6)
        server.resetMetrics()

        var samples: [Double] = []
        for _ in 0..<2 {
            let start = CACurrentMediaTime()
            for q in queries {
                let words = try await askOnce(q)
                XCTAssertEqual(words.count, 6)
            }
            samples.append((CACurrentMediaTime() - start) * 1000)
        }
        let m = server.metrics
        var out = stats(samples)
        out["queriesPerRun"] = Double(queries.count)
        out["uniqueQueriesPerRun"] = 2
        out["httpRequests"] = Double(m.httpRequests)
        out["tcpAccepts"] = Double(m.tcpAccepts)
        record("suggest.repeatQueries", out)

        // Pure parse microbenchmark
        let sampleJSON = Data(#"["swift",["swift concurrency","swift package manager","swiftui","swift 6","swift actor","swift async","swift extra"]]"#.utf8)
        for _ in 0..<100 { _ = EngineSuggest.parse(sampleJSON, asked: "swift") }
        let parseCount = 2000
        let parseStart = CACurrentMediaTime()
        var parsedTotal = 0
        for _ in 0..<parseCount {
            parsedTotal += EngineSuggest.parse(sampleJSON, asked: "swift").count
        }
        let parseTotalMs = (CACurrentMediaTime() - parseStart) * 1000
        XCTAssertEqual(parsedTotal, parseCount * 6)
        record("suggest.parse", [
            "calls": Double(parseCount),
            "totalMs": parseTotalMs,
            "usPerCall": (parseTotalMs * 1000.0) / Double(parseCount),
        ])
    }

    // MARK: - (d) LiveFolders / Feed conditional refresh & parse

    /// Measures repeated `Feed.load` refreshes across 6 × 64 KiB RSS 2.0 feeds
    /// serving `ETag` + `Last-Modified` with simulated RTT, plus `Feed.parse`.
    func testLiveFoldersConditionalRefresh() async throws {
        let feedCount = 6
        var routes: [String: LocalNetBenchServer.Route] = [:]
        var sampleFeed = Data()
        for i in 0..<feedCount {
            let xml = LocalNetBenchServer.syntheticRSSFeed(id: i, itemCount: 25, approxBytes: 64 * 1024)
            if i == 0 { sampleFeed = xml }
            routes["/feed-\(i).xml"] = .fixed(.init(
                contentType: "application/rss+xml; charset=utf-8",
                body: xml,
                etag: "\"feed-\(i)-v1\"",
                lastModified: "Mon, 01 Dec 2025 12:00:00 GMT"
            ))
        }
        let server = try LocalNetBenchServer(
            routes: routes,
            acceptDelayMs: 10,
            responseDelayMs: 15
        )
        defer { server.stop() }

        let urls = (0..<feedCount).map { server.url("/feed-\($0).xml") }

        // Cold batch (serial, matching LiveFolders/Feed.load sequential baseline)
        let coldStart = CACurrentMediaTime()
        for url in urls {
            let result = await Feed.load(url)
            guard case .success(let read) = result else {
                XCTFail("Feed.load failed for \(url)")
                return
            }
            XCTAssertEqual(read.items.count, LiveFolders.most)
        }
        let coldMs = (CACurrentMediaTime() - coldStart) * 1000
        let coldMetrics = server.metrics
        server.resetMetrics()

        // 3 unchanged repeat batches (captures ETag/304 & bandwidth savings)
        var repeatSamples: [Double] = []
        for _ in 0..<3 {
            let start = CACurrentMediaTime()
            for url in urls {
                let result = await Feed.load(url)
                guard case .success(let read) = result else {
                    XCTFail("Feed.load repeat failed for \(url)")
                    return
                }
                XCTAssertEqual(read.items.count, LiveFolders.most)
            }
            repeatSamples.append((CACurrentMediaTime() - start) * 1000)
        }
        let repMetrics = server.metrics
        var out = stats(repeatSamples)
        out["coldMs"] = coldMs
        out["coldBytesSent"] = Double(coldMetrics.bytesSent)
        out["coldTcpAccepts"] = Double(coldMetrics.tcpAccepts)
        out["repeatHttpRequests"] = Double(repMetrics.httpRequests)
        out["repeatTcpAccepts"] = Double(repMetrics.tcpAccepts)
        out["repeatBytesSent"] = Double(repMetrics.bytesSent)
        out["status304Count"] = Double(repMetrics.status304Count)
        record("liveFolders.conditionalRefresh", out)

        // Pure XML parse microbenchmark
        let feedURL = server.url("/feed-0.xml")
        for _ in 0..<10 { _ = Feed.parse(sampleFeed, url: feedURL) }
        var parseSamples: [Double] = []
        for _ in 0..<60 {
            let start = CACurrentMediaTime()
            let read = Feed.parse(sampleFeed, url: feedURL)
            parseSamples.append((CACurrentMediaTime() - start) * 1000)
            XCTAssertEqual(read?.items.count, LiveFolders.most)
        }
        record("liveFolders.parse64k", stats(parseSamples))
    }

    // MARK: - (e) CustomFilters unchanged refresh & startup manifest

    /// Measures `CustomFilters` refreshing 4 × 1,200-rule EasyList subscriptions
    /// over `LocalNetBenchServer`: cold `updateNow()`, 3 unchanged `updateNow()`
    /// refreshes (counting `onPrepare` recompiles & wire bytes), and cold `start()`
    /// manifest restore.
    func testCustomFiltersUnchangedRefresh() async throws {
        let listCount = 4
        var routes: [String: LocalNetBenchServer.Route] = [:]
        for i in 0..<listCount {
            let data = LocalNetBenchServer.syntheticFilterList(id: i, ruleCount: 1200)
            routes["/filters-\(i).txt"] = .fixed(.init(
                contentType: "text/plain; charset=utf-8",
                body: data,
                etag: "\"filters-\(i)-v1\"",
                lastModified: "Mon, 01 Dec 2025 12:00:00 GMT"
            ))
        }
        let server = try LocalNetBenchServer(
            routes: routes,
            acceptDelayMs: 5,
            responseDelayMs: 15
        )
        defer { server.stop() }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("netbench-filters-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "netbench-filters-\(UUID().uuidString)"
        let settings = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { settings.removePersistentDomain(forName: suite) }

        let store = try XCTUnwrap(WKContentRuleListStore(url: dir.appendingPathComponent("rules", isDirectory: true)))
        let shield = Shield(store: store, settings: settings)
        let cache = dir.appendingPathComponent("cache", isDirectory: true)

        let fetchConfig = URLSessionConfiguration.ephemeral
        fetchConfig.urlCache = nil
        fetchConfig.httpCookieStorage = nil
        let fetchSession = URLSession(configuration: fetchConfig)
        defer { fetchSession.finishTasksAndInvalidate() }

        // Map CustomFilters' HTTPS subscription URLs onto our loopback server.
        let subscriptionURLs = (0..<listCount).map { "https://bench.invalid/filters-\($0).txt" }
        settings.set(true, forKey: "shield.custom")
        settings.set(subscriptionURLs, forKey: "shield.lists")

        var prepareCount = 0
        let loopbackFetch: (URL) async throws -> Data = { url in
            let local = server.url(url.path)
            let (data, response) = try await fetchSession.data(from: local)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            return data
        }

        let filters = CustomFilters(
            settings: settings,
            cache: cache,
            store: store,
            shield: shield,
            onPrepare: { prepareCount += 1 },
            fetch: loopbackFetch
        )
        defer { filters.setEnabled(false) }

        // Cold download + compile
        let coldStart = CACurrentMediaTime()
        filters.start()
        try await waitUntil(timeoutSeconds: 15) {
            !filters.refreshing && !filters.compiling && filters.ruleCount >= listCount * 1200
        }
        let coldMs = (CACurrentMediaTime() - coldStart) * 1000
        let coldPrepares = prepareCount
        let coldMetrics = server.metrics
        server.resetMetrics()
        prepareCount = 0

        // 3 unchanged updateNow() refreshes
        let clock = LoopClock()
        clock.start()
        defer { clock.stop() }

        var unchangedSamples: [Double] = []
        for _ in 0..<3 {
            let start = CACurrentMediaTime()
            filters.updateNow()
            try await waitUntil(timeoutSeconds: 15) {
                !filters.refreshing && !filters.compiling
            }
            unchangedSamples.append((CACurrentMediaTime() - start) * 1000)
        }
        let loopSummary = LoopClock.summary(clock.marked + clock.unmarked)
        let unchangedMetrics = server.metrics

        // Cold startup manifest restore with a fresh CustomFilters instance
        var restorePrepares = 0
        let restored = CustomFilters(
            settings: settings,
            cache: cache,
            store: store,
            shield: shield,
            onPrepare: { restorePrepares += 1 },
            fetch: loopbackFetch
        )
        defer { restored.setEnabled(false) }
        let restoreStart = CACurrentMediaTime()
        restored.start()
        try await waitUntil(timeoutSeconds: 10) {
            !restored.compiling && restored.ruleCount >= listCount * 1200
        }
        let startupRestoreMs = (CACurrentMediaTime() - restoreStart) * 1000

        var out = stats(unchangedSamples)
        out["coldMs"] = coldMs
        out["coldPrepares"] = Double(coldPrepares)
        out["coldBytesSent"] = Double(coldMetrics.bytesSent)
        out["unchangedPrepares"] = Double(prepareCount)
        out["unchangedHttpRequests"] = Double(unchangedMetrics.httpRequests)
        out["unchangedBytesSent"] = Double(unchangedMetrics.bytesSent)
        out["status304Count"] = Double(unchangedMetrics.status304Count)
        out["startupRestoreMs"] = startupRestoreMs
        out["startupRestorePrepares"] = Double(restorePrepares)
        out["loopP95Ms"] = loopSummary["p95"] ?? 0
        out["loopMaxMs"] = loopSummary["max"] ?? 0
        record("customFilters.unchangedRefresh", out)
    }

    // MARK: - (g) ProxyNetwork.kept concurrent burst & connection reuse

    /// Measures:
    /// 1. 32-way concurrent cold-start burst on `ProxyNetwork.kept` (exposes TOCTOU stampede).
    /// 2. 2,000 hot-path `ProxyNetwork.kept` + `ProxyNetwork.stamp` acquisitions.
    /// 3. 20 sequential loopback GETs comparing pooled `ProxyNetwork.kept` vs per-request ephemeral `URLSession`.
    func testProxyNetworkKeptBurst() async throws {
        // 1. Cold-start concurrent burst (32 threads racing on a fresh purpose key)
        var burstSamples: [Double] = []
        var totalMakes = 0
        let makeLock = NSLock()

        for run in 0..<5 {
            let purpose = "netbench-cold-burst-\(UUID().uuidString)-\(run)"
            var makesThisRun = 0
            let start = CACurrentMediaTime()
            DispatchQueue.concurrentPerform(iterations: 32) { _ in
                _ = ProxyNetwork.kept(purpose) {
                    makeLock.lock()
                    makesThisRun += 1
                    makeLock.unlock()
                    let cfg = URLSessionConfiguration.ephemeral
                    ProxyNetwork.stamp(cfg)
                    return URLSession(configuration: cfg)
                }
            }
            burstSamples.append((CACurrentMediaTime() - start) * 1000)
            totalMakes += makesThisRun
        }
        var burstOut = stats(burstSamples)
        burstOut["threads"] = 32
        burstOut["makeInvocationsPerBurst"] = Double(totalMakes) / 5.0
        burstOut["makeInvocationsTotal"] = Double(totalMakes)
        record("proxy.keptColdBurst", burstOut)

        // 2. Hot-path lookup + stamp overhead
        let hotPurpose = "netbench-hot-\(UUID().uuidString)"
        _ = ProxyNetwork.kept(hotPurpose) {
            let cfg = URLSessionConfiguration.ephemeral
            ProxyNetwork.stamp(cfg)
            return URLSession(configuration: cfg)
        }
        let hotCalls = 2000
        let hotStart = CACurrentMediaTime()
        for _ in 0..<hotCalls {
            _ = ProxyNetwork.kept(hotPurpose) { URLSession(configuration: .ephemeral) }
        }
        let hotMs = (CACurrentMediaTime() - hotStart) * 1000
        record("proxy.keptHotPath", [
            "calls": Double(hotCalls),
            "totalMs": hotMs,
            "usPerCall": (hotMs * 1000.0) / Double(hotCalls),
        ])

        // 3. Connection reuse: pooled ProxyNetwork.kept vs fresh ephemeral session
        let server = try LocalNetBenchServer(
            routes: [
                "/ping": .fixed(.init(contentType: "application/json", body: Data("{\"ok\":true}".utf8))),
            ],
            acceptDelayMs: 15,
            responseDelayMs: 2
        )
        defer { server.stop() }
        let pingURL = server.url("/ping")
        let reqCount = 20

        let pooledPurpose = "netbench-reuse-\(UUID().uuidString)"
        let pooledSession = ProxyNetwork.kept(pooledPurpose) {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.urlCache = nil
            cfg.httpCookieStorage = nil
            ProxyNetwork.stamp(cfg)
            return URLSession(configuration: cfg)
        }

        let pooledStart = CACurrentMediaTime()
        for _ in 0..<reqCount {
            let (_, resp) = try await pooledSession.data(from: pingURL)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        }
        let pooledMs = (CACurrentMediaTime() - pooledStart) * 1000
        let pooledM = server.metrics
        server.resetMetrics()

        let ephemStart = CACurrentMediaTime()
        for _ in 0..<reqCount {
            let cfg = URLSessionConfiguration.ephemeral
            cfg.urlCache = nil
            cfg.httpCookieStorage = nil
            let s = URLSession(configuration: cfg)
            defer { s.finishTasksAndInvalidate() }
            let (_, resp) = try await s.data(from: pingURL)
            XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        }
        let ephemMs = (CACurrentMediaTime() - ephemStart) * 1000
        let ephemM = server.metrics

        record("proxy.connectionReuse", [
            "requests": Double(reqCount),
            "pooledMs": pooledMs,
            "ephemeralMs": ephemMs,
            "speedupRatio": ephemMs / max(0.01, pooledMs),
            "pooledTcpAccepts": Double(pooledM.tcpAccepts),
            "ephemeralTcpAccepts": Double(ephemM.tcpAccepts),
            "pooledReuseRatio": Double(pooledM.httpRequests) / Double(max(1, pooledM.tcpAccepts)),
        ])
    }

    // MARK: - (h) ExtensionFetch cookie lookup, DNR header rules & lane burst

    /// Measures `ExtensionFetch.cookies(for:in:)` over 1,000 seeded cookies,
    /// `ExtensionFetch.headerChanges` on 200 DNR rules × 200 URLs, and
    /// `ExtensionFetch.within` 16-way lane burst.
    func testExtensionFetchCookieAndBurst() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("ExtensionFetch requires macOS 15.4+")
        }
        try await runExtensionFetchBench()
    }

    @available(macOS 15.4, *)
    private func runExtensionFetchBench() async throws {
        // 1. Seed 1,000 cookies across 200 domains + 5 for 127.0.0.1
        let store = WKWebsiteDataStore.nonPersistent()
        let jar = store.httpCookieStore
        let future = Date().addingTimeInterval(3600)

        for d in 0..<200 {
            let domain = "site\(d).bench.example"
            for c in 0..<5 {
                if let cookie = HTTPCookie(properties: [
                    .name: "c\(c)",
                    .value: "val-\(d)-\(c)",
                    .domain: ".\(domain)",
                    .path: "/",
                    .expires: future,
                ]) {
                    await jar.setCookie(cookie)
                }
            }
        }
        for c in 0..<5 {
            if let cookie = HTTPCookie(properties: [
                .name: "local_\(c)",
                .value: "v\(c)",
                .domain: "127.0.0.1",
                .path: "/",
                .expires: future,
            ]) {
                await jar.setCookie(cookie)
            }
        }

        let target = URL(string: "http://127.0.0.1:8080/api/v1/items")!
        let warmupCookies = await ExtensionFetch.cookies(for: target, in: store)
        XCTAssertEqual(warmupCookies.count, 5)

        let clock = LoopClock()
        clock.start()
        defer { clock.stop() }

        var seqSamples: [Double] = []
        for _ in 0..<40 {
            let start = CACurrentMediaTime()
            let matched = await ExtensionFetch.cookies(for: target, in: store)
            seqSamples.append((CACurrentMediaTime() - start) * 1000)
            XCTAssertEqual(matched.count, 5)
        }

        let concStart = CACurrentMediaTime()
        let concCounts = await withTaskGroup(of: Int.self) { group -> [Int] in
            for _ in 0..<16 {
                group.addTask { @MainActor in
                    await ExtensionFetch.cookies(for: target, in: store).count
                }
            }
            var counts: [Int] = []
            for await n in group { counts.append(n) }
            return counts
        }
        let concTotalMs = (CACurrentMediaTime() - concStart) * 1000
        XCTAssertTrue(concCounts.allSatisfy { $0 == 5 })

        let loopSummary = LoopClock.summary(clock.marked + clock.unmarked)
        var cookieOut = stats(seqSamples)
        cookieOut["seededCookies"] = 1005
        cookieOut["concurrent16TotalMs"] = concTotalMs
        cookieOut["loopP95Ms"] = loopSummary["p95"] ?? 0
        cookieOut["loopMaxMs"] = loopSummary["max"] ?? 0
        record("extFetch.cookies", cookieOut)

        // 2. DNR headerChanges: 200 rules × 200 URLs
        var rules: [[String: Any]] = []
        rules.reserveCapacity(200)
        for i in 0..<200 {
            let condition: [String: Any]
            if i % 4 == 0 {
                condition = [
                    "urlFilter": "||api\(i % 20).bench.example/v1/*",
                    "requestMethods": ["get", "post"],
                ]
            } else if i % 4 == 1 {
                condition = [
                    "regexFilter": "^https://api\(i % 20)\\.bench\\.example/v1/items/[0-9]+$",
                ]
            } else {
                condition = [
                    "requestDomains": ["api\(i % 25).bench.example", "cdn\(i % 25).bench.example"],
                ]
            }
            rules.append([
                "id": i + 1,
                "priority": (i % 5) + 1,
                "action": [
                    "type": "modifyHeaders",
                    "requestHeaders": [
                        ["header": "X-Bench-\(i % 10)", "operation": "set", "value": "v\(i)"],
                    ],
                ],
                "condition": condition,
            ])
        }
        let testURLs = (0..<200).map { i in
            URL(string: "https://api\(i % 20).bench.example/v1/items/\(i)")!
        }

        // Warmup
        _ = ExtensionFetch.headerChanges(rules, url: testURLs[0], method: "GET")

        let rulesStart = CACurrentMediaTime()
        var totalChanges = 0
        for u in testURLs {
            if let changes = ExtensionFetch.headerChanges(rules, url: u, method: "GET") {
                totalChanges += changes.count
            }
        }
        let rulesTotalMs = (CACurrentMediaTime() - rulesStart) * 1000
        XCTAssertGreaterThan(totalChanges, 0)
        record("extFetch.headerRules", [
            "rules": 200,
            "urls": 200,
            "totalMs": rulesTotalMs,
            "usPerEval": (rulesTotalMs * 1000.0) / 200.0,
            "matchedChanges": Double(totalChanges),
        ])

        let compiledRules = ExtensionFetch.CompiledHeaderRules.compile(rules)
        let compiledStart = CACurrentMediaTime()
        var compiledChanges = 0
        for u in testURLs {
            if let changes = compiledRules.evaluate(url: u, method: "GET") {
                compiledChanges += changes.count
            }
        }
        let compiledTotalMs = (CACurrentMediaTime() - compiledStart) * 1000
        XCTAssertEqual(compiledChanges, totalChanges)
        record("extFetch.compiledHeaderRules", [
            "rules": 200,
            "urls": 200,
            "totalMs": compiledTotalMs,
            "usPerEval": (compiledTotalMs * 1000.0) / 200.0,
            "matchedChanges": Double(compiledChanges),
        ])

        // 3. ExtensionFetch.within lane burst (16 concurrent tasks on one lane)
        let laneID = "netbench-lane-\(UUID().uuidString)"
        let laneStart = CACurrentMediaTime()
        let results = await withTaskGroup(of: Bool.self) { group -> [Bool] in
            for _ in 0..<16 {
                group.addTask {
                    let value: Int? = await ExtensionFetch.within(1.0, lane: laneID) {
                        usleep(10_000) // 10 ms rule evaluation work
                        return 1
                    }
                    return value != nil
                }
            }
            var out: [Bool] = []
            for await ok in group { out.append(ok) }
            return out
        }
        let laneTotalMs = (CACurrentMediaTime() - laneStart) * 1000
        let accepted = results.filter { $0 }.count
        let dropped = results.count - accepted
        record("extFetch.laneBurst", [
            "submitted": 16,
            "accepted": Double(accepted),
            "dropped": Double(dropped),
            "totalMs": laneTotalMs,
        ])
    }

    // MARK: - (i) ExtensionSocket WebSocket burst & echo RTT

    /// Exercises `ExtensionSocket.configuration` + `URLSessionWebSocketTask` on
    /// `delegateQueue: .main` (mirroring `ExtensionSocket.swift:30`) against
    /// `LocalNetBenchServer`'s RFC 6455 `/ws` endpoint:
    /// 1. 500 × 128 B text frame burst
    /// 2. 200 × 4 KiB binary frame burst (with base64 encode mirroring `ExtensionSocket.swift:135`)
    /// 3. 50 echo RTT ping-pongs
    func testExtensionSocketBurst() async throws {
        guard #available(macOS 15.4, *) else {
            throw XCTSkip("ExtensionSocket requires macOS 15.4+")
        }
        try await runExtensionSocketBench()
    }

    @available(macOS 15.4, *)
    private func runExtensionSocketBench() async throws {
        let textCount = 500
        let binaryCount = 200
        let binarySize = 4096
        let server = try LocalNetBenchServer(routes: [
            "/ws-text": .webSocket(.burst(count: textCount, size: 128, binary: false, waitForTrigger: true)),
            "/ws-bin": .webSocket(.burst(count: binaryCount, size: binarySize, binary: true, waitForTrigger: true)),
            "/ws-echo": .webSocket(.echo),
        ])
        defer { server.stop() }

        let config = ExtensionSocket.configuration
        ProxyNetwork.stamp(config)
        let session = URLSession(configuration: config, delegate: nil, delegateQueue: .main)
        defer { session.finishTasksAndInvalidate() }

        // 1. Text burst
        let textClock = LoopClock()
        textClock.start()
        defer { textClock.stop() }

        let textTask = session.webSocketTask(with: server.wsURL("/ws-text"))
        textTask.resume()
        let textStart = CACurrentMediaTime()
        try await textTask.send(.string("go"))
        var textReceived = 0
        while true {
            let msg = try await textTask.receive()
            if case .string(let s) = msg {
                if s == "done" { break }
                textReceived += 1
            }
        }
        let textMs = (CACurrentMediaTime() - textStart) * 1000
        textTask.cancel(with: .normalClosure, reason: nil)
        XCTAssertEqual(textReceived, textCount)
        let textLoop = LoopClock.summary(textClock.marked + textClock.unmarked)

        record("extSocket.textBurst", [
            "frames": Double(textCount),
            "wallMs": textMs,
            "framesPerSec": Double(textCount) / max(0.0001, textMs / 1000.0),
            "loopP95Ms": textLoop["p95"] ?? 0,
            "loopMaxMs": textLoop["max"] ?? 0,
        ])

        // 2. Binary burst + base64 encode (mirroring ExtensionSocket.swift:135)
        let binClock = LoopClock()
        binClock.start()
        defer { binClock.stop() }

        let binTask = session.webSocketTask(with: server.wsURL("/ws-bin"))
        binTask.resume()
        let binStart = CACurrentMediaTime()
        try await binTask.send(.string("go"))
        var binReceived = 0
        var b64Chars = 0
        while true {
            let msg = try await binTask.receive()
            switch msg {
            case .string(let s) where s == "done":
                break
            case .data(let data):
                b64Chars += data.base64EncodedString().count
                binReceived += 1
                continue
            default:
                continue
            }
            break
        }
        let binMs = (CACurrentMediaTime() - binStart) * 1000
        binTask.cancel(with: .normalClosure, reason: nil)
        XCTAssertEqual(binReceived, binaryCount)
        XCTAssertGreaterThan(b64Chars, 0)
        let binLoop = LoopClock.summary(binClock.marked + binClock.unmarked)
        let totalMB = Double(binaryCount * binarySize) / (1024.0 * 1024.0)

        record("extSocket.binaryBurst", [
            "frames": Double(binaryCount),
            "frameBytes": Double(binarySize),
            "wallMs": binMs,
            "throughputMBps": totalMB / max(0.0001, binMs / 1000.0),
            "loopP95Ms": binLoop["p95"] ?? 0,
            "loopMaxMs": binLoop["max"] ?? 0,
        ])

        // 3. Echo RTT
        let echoTask = session.webSocketTask(with: server.wsURL("/ws-echo"))
        echoTask.resume()
        // Warmup echo
        try await echoTask.send(.string("ping-warm"))
        _ = try await echoTask.receive()

        var rttSamples: [Double] = []
        for i in 0..<50 {
            let start = CACurrentMediaTime()
            try await echoTask.send(.string("ping-\(i)"))
            let reply = try await echoTask.receive()
            rttSamples.append((CACurrentMediaTime() - start) * 1000)
            if case .string(let s) = reply {
                XCTAssertEqual(s, "ping-\(i)")
            } else {
                XCTFail("Expected text echo reply")
            }
        }
        echoTask.cancel(with: .normalClosure, reason: nil)
        record("extSocket.echoRtt", stats(rttSamples))
    }

    // MARK: - (j) AIClient SSE throughput & keep-alive reuse

    /// Measures `AIClient.shared.stream` via `AIProvider.mock` across OpenAI
    /// (`.onePerWrite`, `.coalesced(4096)`, `.splitBoundary`), Anthropic
    /// (`.onePerWrite`), and keep-alive reuse across 5 consecutive streams,
    /// with `LoopClock` measuring MainActor run-loop stalls.
    func testAIClientSSEThroughput() async throws {
        let tokenCount = 1000
        let splitTokens = 500
        let server = try LocalNetBenchServer(routes: [
            "/openAI/chat/completions": .sse(.init(format: .openAI, tokenCount: tokenCount, framing: .onePerWrite)),
            "/anthropic/messages": .sse(.init(format: .anthropic, tokenCount: tokenCount, framing: .onePerWrite)),
        ])
        defer { server.stop() }

        AIProvider.mock = server.baseURL
        defer { AIProvider.mock = nil }

        let prompt = [AIMessage(role: .user, text: "Summarize this page.")]

        func countTokens(_ text: String) -> Int {
            var count = 0
            var search = text.startIndex..<text.endIndex
            while let range = text.range(of: "tok_", range: search) {
                count += 1
                search = range.upperBound..<text.endIndex
            }
            return count
        }

        func runSSE(
            label: String,
            provider: AIProvider,
            expectedTokens: Int,
            runs: Int = 3
        ) async throws {
            var warmAnswer = ""
            for try await piece in AIClient.shared.stream(provider, model: provider.defaultModel, system: "Brief.", messages: prompt, key: "bench-key") {
                warmAnswer += piece
            }
            XCTAssertEqual(countTokens(warmAnswer), expectedTokens)
            server.resetMetrics()

            let clock = LoopClock()
            clock.start()
            defer { clock.stop() }

            var samples: [Double] = []
            var hops = 0
            for _ in 0..<runs {
                let start = CACurrentMediaTime()
                var answer = ""
                var pieces = 0
                for try await piece in AIClient.shared.stream(provider, model: provider.defaultModel, system: "Brief.", messages: prompt, key: "bench-key") {
                    answer += piece
                    pieces += 1
                }
                samples.append((CACurrentMediaTime() - start) * 1000)
                hops += pieces
                XCTAssertEqual(countTokens(answer), expectedTokens)
                XCTAssertTrue(answer.contains("tok_0 "))
                XCTAssertTrue(answer.contains("tok_\(expectedTokens - 1) "))
            }

            let loop = LoopClock.summary(clock.marked + clock.unmarked)
            let m = server.metrics
            var out = stats(samples)
            let p50Sec = max(0.0001, (out["p50Ms"] ?? 1) / 1000.0)
            out["tokensPerRun"] = Double(expectedTokens)
            out["tokensPerSec"] = Double(expectedTokens) / p50Sec
            out["yieldsPerRun"] = Double(hops) / Double(runs)
            out["tcpAccepts"] = Double(m.tcpAccepts)
            out["httpRequests"] = Double(m.httpRequests)
            out["bytesSent"] = Double(m.bytesSent)
            out["loopP95Ms"] = loop["p95"] ?? 0
            out["loopMaxMs"] = loop["max"] ?? 0
            record(label, out)
        }

        // 1. OpenAI onePerWrite
        try await runSSE(label: "ai.sse.openai.onePerWrite", provider: .openAI, expectedTokens: tokenCount)

        // 2. OpenAI coalesced(4096)
        server.setRoute("/openAI/chat/completions", .sse(.init(format: .openAI, tokenCount: tokenCount, framing: .coalesced(4096))))
        try await runSSE(label: "ai.sse.openai.coalesced", provider: .openAI, expectedTokens: tokenCount)

        // 3. OpenAI splitBoundary (multibyte UTF-8 split at 97B boundaries)
        server.setRoute("/openAI/chat/completions", .sse(.init(format: .openAI, tokenCount: splitTokens, framing: .splitBoundary)))
        try await runSSE(label: "ai.sse.openai.splitBoundary", provider: .openAI, expectedTokens: splitTokens)

        // 4. Anthropic onePerWrite
        try await runSSE(label: "ai.sse.anthropic.onePerWrite", provider: .anthropic, expectedTokens: tokenCount)

        // 5. Keep-alive connection reuse across 5 consecutive streams with acceptDelayMs = 15
        let reuseServer = try LocalNetBenchServer(
            routes: [
                "/openAI/chat/completions": .sse(.init(format: .openAI, tokenCount: 200, framing: .coalesced(4096))),
            ],
            acceptDelayMs: 15
        )
        defer { reuseServer.stop() }
        AIProvider.mock = reuseServer.baseURL

        let reuseStart = CACurrentMediaTime()
        for _ in 0..<5 {
            var answer = ""
            for try await piece in AIClient.shared.stream(.openAI, model: AIProvider.openAI.defaultModel, system: "Brief.", messages: prompt, key: "bench-key") {
                answer += piece
            }
            XCTAssertEqual(countTokens(answer), 200)
        }
        let reuseMs = (CACurrentMediaTime() - reuseStart) * 1000
        let rm = reuseServer.metrics
        record("ai.sse.keepAliveReuse", [
            "streams": 5,
            "totalMs": reuseMs,
            "tcpAccepts": Double(rm.tcpAccepts),
            "httpRequests": Double(rm.httpRequests),
            "reuseRatio": Double(rm.httpRequests) / Double(max(1, rm.tcpAccepts)),
        ])
    }

    // MARK: - (k) Sync idle pass & profile snapshot

    /// Measures `Sync.shared.pass()` when completely idle (unchanged state)
    /// over a profile seeded with 300 bookmarks across 10 folders, plus
    /// `Sync.items(of:base:)` snapshot/encode latency and `LoopClock` stalls.
    func testSyncIdlePass() async throws {
        let syncDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("netbench-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: syncDir) }

        let bookmarks = Profiles.bookmarks(Profile.personalID)
        let priorRoots = bookmarks.roots
        defer {
            Sync.shared.turnOff()
            bookmarks.adopt(priorRoots)
            Disk.drain()
        }

        // Seed 300 bookmarks in 10 folders
        var folders: [Bookmark] = []
        for f in 0..<10 {
            var children: [Bookmark] = []
            for i in 0..<30 {
                children.append(Bookmark(
                    title: "Bench Bookmark \(f)-\(i)",
                    url: "https://site-\(f)-\(i).bench.example/path/\(i)"
                ))
            }
            folders.append(Bookmark(title: "Folder \(f)", url: nil, children: children))
        }
        bookmarks.adopt(folders)
        Disk.drain()

        // Turn on sync and wait for the initial joining pass to complete
        Sync.shared.turnOn(syncDir)
        try await waitUntil(timeoutSeconds: 10) { Sync.shared.lastSynced != nil }
        // Let any self-write folder watcher settle
        try await Task.sleep(for: .milliseconds(300))

        // Measure 10 idle passes
        let clock = LoopClock()
        clock.start()
        defer { clock.stop() }

        var passSamples: [Double] = []
        for _ in 0..<10 {
            let before = Sync.shared.lastSynced
            let start = CACurrentMediaTime()
            Sync.shared.pass()
            try await waitUntil(timeoutSeconds: 10, pollMs: 1) {
                Sync.shared.lastSynced != before
            }
            passSamples.append((CACurrentMediaTime() - start) * 1000)
        }
        let loop = LoopClock.summary(clock.marked + clock.unmarked)

        // Also measure pure Sync.items(of:base:) profile snapshot cost
        var snapSamples: [Double] = []
        for _ in 0..<20 {
            let start = CACurrentMediaTime()
            let items = Sync.items(of: Profile.personalID, base: [:])
            snapSamples.append((CACurrentMediaTime() - start) * 1000)
            XCTAssertGreaterThan(items.count, 10)
        }
        let snapStats = stats(snapSamples)

        var out = stats(passSamples)
        out["seededBookmarks"] = 300
        out["snapshotP50Ms"] = snapStats["p50Ms"] ?? 0
        out["snapshotP95Ms"] = snapStats["p95Ms"] ?? 0
        out["loopP95Ms"] = loop["p95"] ?? 0
        out["loopMaxMs"] = loop["max"] ?? 0
        record("sync.idlePass", out)
    }

    // MARK: - (l) AgentControl AF_UNIX socket throughput & redaction

    /// Measures `AgentControl` over its real `AF_UNIX` socket (staying within
    /// `AgentPace.burst == 8` so no artificial pace delay is measured):
    /// 1. 3 `status` JSON-line RTTs
    /// 2. 5 large `tabs` JSON-line transfers over 120 open tabs (~100 KiB+ per reply,
    ///    exceeding macOS's 8 KiB default `SO_SNDBUF` to exercise `AF_UNIX` flush/outbox)
    /// 3. 5 `AgentControl.blackedOut` 1440×900 PNG redaction encodes on `@MainActor`
    func testAgentControlSocketThroughput() async throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)

        let browser = Browser(record: WindowRecord())
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: 1000, height: 700),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        browser.window = window
        window.orderFrontRegardless()
        Browsers.register(browser)

        for i in 0..<120 {
            if browser.tabs.last?.isBlank == false { browser.newTab() }
            let longPath = String(repeating: "segment-\(i)-", count: 40)
            browser.tabs.last?.restore(
                url: URL(string: "https://agent-tab-\(i).bench.example/\(longPath)")!,
                title: "Benchmark Tab \(i) — \(String(repeating: "Long Title Text ", count: 10))"
            )
        }

        let control = AgentControl.shared
        control.stop()
        control.start()
        XCTAssertTrue(control.running)

        var clientFD: Int32 = -1
        defer {
            if clientFD >= 0 { Darwin.close(clientFD) }
            control.stop()
            browser.closeAll()
            window.contentView = nil
            window.close()
        }

        let fd = try Self.connectUnixSocket(path: AgentControl.socket.path)
        clientFD = fd

        // Send requests on a background queue while MainActor runs AgentControl's accept/greet/answerForTest.
        let ioQueue = DispatchQueue(label: "search.netbench.agent-client")
        func encodeLine(_ payload: [String: Any]) throws -> Data {
            var line = try JSONSerialization.data(withJSONObject: payload)
            line.append(0x0A)
            return line
        }

        let helloWire = try encodeLine(["do": "hello", "client": "net-bench"])
        async let helloReplyTask = Self.unixRoundTrip(fd: fd, wire: helloWire, queue: ioQueue)
        try await waitUntil(timeoutSeconds: 5) {
            control.session?.consent.state == .asking
        }
        control.answerForTest(allow: true, seesTabs: true)
        let helloData = try await helloReplyTask
        let helloJSON = try JSONSerialization.jsonObject(with: helloData) as? [String: Any]
        XCTAssertEqual(helloJSON?["allowed"] as? Bool, true)

        // 1. 3 status RTTs (within AgentPace.burst = 8)
        let statusWire = try encodeLine(["do": "status"])
        var rttSamples: [Double] = []
        for _ in 0..<3 {
            let start = CACurrentMediaTime()
            let data = try await Self.unixRoundTrip(fd: fd, wire: statusWire, queue: ioQueue)
            rttSamples.append((CACurrentMediaTime() - start) * 1000)
            XCTAssertFalse(data.isEmpty)
        }
        record("agent.statusRtt", stats(rttSamples))

        // 2. 5 large tabs transfers (120 tabs with long URLs/titles -> ~100 KiB+ per reply)
        let tabsWire = try encodeLine(["do": "tabs"])
        let clock = LoopClock()
        clock.start()
        defer { clock.stop() }

        var largeSamples: [Double] = []
        var replyBytes = 0
        for _ in 0..<5 {
            let start = CACurrentMediaTime()
            let data = try await Self.unixRoundTrip(fd: fd, wire: tabsWire, queue: ioQueue)
            largeSamples.append((CACurrentMediaTime() - start) * 1000)
            replyBytes = data.count
            XCTAssertGreaterThan(replyBytes, 32 * 1024)
        }
        let loop = LoopClock.summary(clock.marked + clock.unmarked)
        var largeOut = stats(largeSamples)
        largeOut["replyBytes"] = Double(replyBytes)
        largeOut["loopP95Ms"] = loop["p95"] ?? 0
        largeOut["loopMaxMs"] = loop["max"] ?? 0
        record("agent.tabsTransfer", largeOut)

        // 3. AgentControl.blackedOut 1440×900 PNG redaction on @MainActor
        let width = 1440, height = 900
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: width * 4,
            bitsPerPixel: 32
        ))
        if let ptr = rep.bitmapData {
            for y in 0..<height {
                for x in 0..<width {
                    let off = (y * width + x) * 4
                    ptr[off] = UInt8((x &* 3) & 0xFF)
                    ptr[off + 1] = UInt8((y &* 5) & 0xFF)
                    ptr[off + 2] = UInt8(((x ^ y) &* 7) & 0xFF)
                    ptr[off + 3] = 255
                }
            }
        }
        let boxes: [[Double]] = [
            [100, 100, 220, 40],
            [400, 200, 300, 60],
            [800, 350, 180, 45],
            [200, 600, 260, 50],
            [950, 720, 200, 40],
        ]
        _ = AgentControl.blackedOut(rep, boxes: boxes, scale: 1.0)
        var pngSamples: [Double] = []
        var pngBytes = 0
        for _ in 0..<5 {
            let start = CACurrentMediaTime()
            let png = AgentControl.blackedOut(rep, boxes: boxes, scale: 1.0)
            pngSamples.append((CACurrentMediaTime() - start) * 1000)
            pngBytes = png?.count ?? 0
            XCTAssertGreaterThan(pngBytes, 1000)
        }
        var pngOut = stats(pngSamples)
        pngOut["pngBytes"] = Double(pngBytes)
        record("agent.blackedOut1440x900", pngOut)
    }

    nonisolated private static func unixRoundTrip(
        fd: Int32,
        wire: Data,
        queue: DispatchQueue
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let ok = wire.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return true }
                    var sent = 0
                    while sent < raw.count {
                        let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { return false }
                        sent += n
                    }
                    return true
                }
                guard ok else {
                    continuation.resume(throwing: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
                    return
                }
                var reply = Data()
                var chunk = [UInt8](repeating: 0, count: 65536)
                while true {
                    let n = Darwin.read(fd, &chunk, chunk.count)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else {
                        continuation.resume(throwing: NSError(domain: NSPOSIXErrorDomain, code: Int(errno)))
                        return
                    }
                    reply.append(contentsOf: chunk.prefix(n))
                    if reply.contains(0x0A) { break }
                }
                continuation.resume(returning: reply)
            }
        }
    }

    private static func connectUnixSocket(path: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let room = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < room else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { sun in
            sun.withMemoryRebound(to: CChar.self, capacity: room) { _ = strlcpy($0, path, room) }
        }
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        return fd
    }

    // MARK: - Bonus High-Signal Slice 1 & 2 Microbenchmarks

    /// Measures `SavedCookies.keeping` + `SavedCookies.missing` across a 2,000-cookie jar
    /// (600 session cookies restored against 1,400 existing cookies).
    func testSessionCookiesDiffOverhead() throws {
        let future = Date().addingTimeInterval(86400)
        var present: [HTTPCookie] = []
        var back: [HTTPCookie] = []
        present.reserveCapacity(2000)
        back.reserveCapacity(600)

        for d in 0..<200 {
            let domain = "site\(d).bench.example"
            for c in 0..<7 {
                if let cookie = HTTPCookie(properties: [
                    .name: "sid_\(c)",
                    .value: "p-\(d)-\(c)",
                    .domain: ".\(domain)",
                    .path: "/",
                    .expires: future,
                ]) {
                    present.append(cookie)
                }
            }
            for c in 0..<3 {
                if let cookie = HTTPCookie(properties: [
                    .name: "sid_\(c)",
                    .value: "s-\(d)-\(c)",
                    .domain: "app.\(domain)",
                    .path: "/app",
                ]) {
                    back.append(cookie)
                    if d < 100 { present.append(cookie) }
                }
            }
        }

        // Warmup
        _ = SavedCookies.keeping(present)
        _ = SavedCookies.missing(back, from: present)

        var keepSamples: [Double] = []
        var missSamples: [Double] = []
        for _ in 0..<20 {
            let t0 = CACurrentMediaTime()
            let kept = SavedCookies.keeping(present)
            keepSamples.append((CACurrentMediaTime() - t0) * 1000)
            XCTAssertEqual(kept.cookies.count, 300)

            let t1 = CACurrentMediaTime()
            let missing = SavedCookies.missing(back, from: present)
            missSamples.append((CACurrentMediaTime() - t1) * 1000)
            XCTAssertGreaterThanOrEqual(missing.count, 0)
        }
        let ks = stats(keepSamples)
        let ms = stats(missSamples)
        record("sessionCookies.diff", [
            "presentCount": Double(present.count),
            "backCount": Double(back.count),
            "keepingP50Ms": ks["p50Ms"] ?? 0,
            "missingP50Ms": ms["p50Ms"] ?? 0,
            "missingP95Ms": ms["p95Ms"] ?? 0,
        ])
    }

    /// Measures `FetchEntry.record(_:trackFile:)` across 2,000 progress updates
    /// (simulating 32 MiB in 16 KiB chunks) with a real partial file and Combine observer.
    func testDownloadProgressOverhead() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("netbench-dl-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: tmp.path, contents: Data(repeating: 0xAB, count: 4096))
        defer { try? FileManager.default.removeItem(at: tmp) }

        let entry = FetchEntry(name: "archive.bin", request: nil, webView: nil)
        entry.destination = tmp
        let progress = Progress(totalUnitCount: 2000 * 16_384)

        var publishes = 0
        let cancellable = entry.objectWillChange.sink { publishes += 1 }
        defer { cancellable.cancel() }

        let clock = LoopClock()
        clock.start()
        defer { clock.stop() }

        var samples: [Double] = []
        var totalPublishes = 0
        for _ in 0..<5 {
            publishes = 0
            let start = CACurrentMediaTime()
            for i in 1...2000 {
                progress.completedUnitCount = Int64(i) * 16_384
                entry.record(progress, trackFile: true)
            }
            samples.append((CACurrentMediaTime() - start) * 1000)
            totalPublishes += publishes
        }
        let loop = LoopClock.summary(clock.marked + clock.unmarked)
        var out = stats(samples)
        out["updatesPerRun"] = 2000
        out["publishesPerRun"] = Double(totalPublishes) / 5.0
        out["loopMaxMs"] = loop["max"] ?? 0
        record("downloads.progressRecord", out)
    }
}
