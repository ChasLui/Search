import AppKit
import CryptoKit
import Foundation
import WebKit
import XCTest
@testable import Search

final class NetAISyncOptTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    // MARK: - AI SSE Parser & Live Streaming

    func testSSEParserChunkBoundariesUTF8AndAllWireFormats() throws {
        let openAI = [
            ": keep-alive\r\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"Hello \"}}]}\n\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"你好🚀世界\"}}]}\r\n",
            "data: [DONE]\n",
            "data: {\"choices\":[{\"delta\":{\"content\":\"ignored\"}}]}\n",
        ].joined()
        for step in [1, 2, 3, 7, 19] {
            var parser = AIClient.SSEParser(wire: .openAI, key: nil)
            var out = ""
            let raw = Data(openAI.utf8)
            var i = 0
            while i < raw.count {
                let end = min(i + step, raw.count)
                try parser.feed(Data(raw[i..<end])) { out += $0 }
                i = end
            }
            try parser.finish { out += $0 }
            XCTAssertEqual(out, "Hello 你好🚀世界", "step=\(step)")
            XCTAssertTrue(parser.finished)
        }

        let anthropic = [
            "event: message_start\ndata: {\"type\":\"message_start\"}\n\n",
            "event: content_block_delta\r\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"A\"}}\r\n\r\n",
            "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"🎉B\"}}\n",
        ].joined()
        var anthParser = AIClient.SSEParser(wire: .anthropic, key: nil)
        var anthOut = ""
        let anthBytes = Data(anthropic.utf8)
        for idx in 0..<anthBytes.count {
            try anthParser.feed(Data([anthBytes[idx]])) { anthOut += $0 }
        }
        try anthParser.finish { anthOut += $0 }
        XCTAssertEqual(anthOut, "A🎉B")

        let gemini = [
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"hidden\",\"thought\":true},{\"text\":\"Visible \"}]}}]}\n",
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"答案\"}]}}]}",
        ].joined()
        var gemParser = AIClient.SSEParser(wire: .gemini, key: nil)
        var gemOut = ""
        let gemBytes = Data(gemini.utf8)
        var offset = 0
        while offset < gemBytes.count {
            let end = min(offset + 5, gemBytes.count)
            try gemParser.feed(Data(gemBytes[offset..<end])) { gemOut += $0 }
            offset = end
        }
        try gemParser.finish { gemOut += $0 }
        XCTAssertEqual(gemOut, "Visible 答案")
    }

    func testSSEParserMidStreamErrorScrubsKey() {
        var parser = AIClient.SSEParser(wire: .anthropic, key: "sk-secret1234567890")
        let payload = "event: error\ndata: {\"type\":\"error\",\"error\":{\"code\":401,\"message\":\"Bad key sk-secret1234567890\"}}\n"
        XCTAssertThrowsError(try parser.feed(Data(payload.utf8)) { _ in }) { error in
            guard case let AIError.http(code, msg) = error else {
                return XCTFail("Expected AIError.http, got \(error)")
            }
            XCTAssertEqual(code, 401)
            XCTAssertFalse(msg.contains("sk-secret1234567890"))
            XCTAssertTrue(msg.contains("••••"))
        }
    }

    private final class LoopbackHTTPServer: @unchecked Sendable {
        let port: UInt16
        private let listenFD: Int32
        private let lock = NSLock()
        private var stopped = false

        init(handler: @escaping @Sendable (String, Int32) -> Void) throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "NetAISyncOptTests", code: 1) }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 16) == 0 else {
                close(fd)
                throw NSError(domain: "NetAISyncOptTests", code: 2)
            }
            var assigned = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let gotName = withUnsafeMutablePointer(to: &assigned) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            guard gotName == 0 else {
                close(fd)
                throw NSError(domain: "NetAISyncOptTests", code: 3)
            }
            self.port = UInt16(bigEndian: assigned.sin_port)
            self.listenFD = fd
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                while let self {
                    self.lock.lock()
                    let isStopped = self.stopped
                    self.lock.unlock()
                    if isStopped { break }
                    let client = Darwin.accept(fd, nil, nil)
                    if client < 0 { continue }
                    DispatchQueue.global(qos: .userInitiated).async {
                        var yesNoSig: Int32 = 1
                        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yesNoSig, socklen_t(MemoryLayout<Int32>.size))
                        var yesNoDelay: Int32 = 1
                        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yesNoDelay, socklen_t(MemoryLayout<Int32>.size))
                        var tv = timeval(tv_sec: 2, tv_usec: 0)
                        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
                        var reqData = Data()
                        var reqBuf = [UInt8](repeating: 0, count: 16384)
                        let sep = Data("\r\n\r\n".utf8)
                        var headerEnd: Range<Data.Index>?
                        while headerEnd == nil && reqData.count < 65536 {
                            let n = Darwin.read(client, &reqBuf, reqBuf.count)
                            if n <= 0 { break }
                            reqData.append(reqBuf, count: n)
                            headerEnd = reqData.range(of: sep)
                        }
                        let headerText: String
                        if let headerEnd {
                            headerText = String(decoding: reqData[..<headerEnd.lowerBound], as: UTF8.self)
                            var contentLength = 0
                            for line in headerText.split(separator: "\r\n") {
                                let parts = line.split(separator: ":", maxSplits: 1)
                                if parts.count == 2 && parts[0].lowercased() == "content-length" {
                                    contentLength = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                                }
                            }
                            let bodyHave = reqData.count - headerEnd.upperBound
                            var remaining = max(0, contentLength - bodyHave)
                            while remaining > 0 {
                                let n = Darwin.read(client, &reqBuf, min(reqBuf.count, remaining))
                                if n <= 0 { break }
                                remaining -= n
                            }
                        } else {
                            headerText = String(decoding: reqData, as: UTF8.self)
                        }
                        let firstLine = headerText.split(separator: "\r\n").first.map(String.init) ?? ""
                        let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                        handler(path, client)
                        Darwin.shutdown(client, SHUT_WR)
                        while Darwin.read(client, &reqBuf, reqBuf.count) > 0 {}
                        close(client)
                    }
                }
            }
        }

        func stop() {
            lock.lock()
            stopped = true
            lock.unlock()
            Darwin.shutdown(listenFD, SHUT_RDWR)
            close(listenFD)
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n <= 0 { break }
                offset += n
            }
        }
    }

    func testAIClientLiveLoopbackSSEFormatsCoalescingAndCancellation() async throws {
        let server = try LoopbackHTTPServer { path, client in
            if path.contains("redirect") {
                let resp = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                Self.writeAll(client, Data(resp.utf8))
                return
            }
            if path.contains("slow") {
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
                Self.writeAll(client, Data(headers.utf8))
                Self.writeAll(client, Data("data: {\"choices\":[{\"delta\":{\"content\":\"first\"}}]}\n\n".utf8))
                for _ in 0..<200 {
                    usleep(20_000)
                    let chunk = Data("data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n\n".utf8)
                    let wrote = chunk.withUnsafeBytes { Darwin.write(client, $0.baseAddress!, $0.count) }
                    if wrote <= 0 { break }
                }
                return
            }
            let headers = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
            Self.writeAll(client, Data(headers.utf8))
            if path.contains("/anthropic/") {
                let body = """
                event: content_block_delta\r
                data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"Anthropic "}}\r
                \r
                event: content_block_delta\r
                data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"🚀OK"}}\r
                \r
                """
                Self.writeAll(client, Data(body.utf8))
            } else if path.contains("/gemini/") {
                let body = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"think\",\"thought\":true},{\"text\":\"Gemini OK\"}]}}]}\n\n"
                Self.writeAll(client, Data(body.utf8))
            } else {
                var body = ""
                for i in 0..<300 {
                    body += "data: {\"choices\":[{\"delta\":{\"content\":\"\(i % 10)\"}}]}\n\n"
                }
                body += "data: [DONE]\n\n"
                Self.writeAll(client, Data(body.utf8))
            }
        }
        defer {
            server.stop()
            AIProvider.mock = nil
        }

        AIProvider.mock = URL(string: "http://127.0.0.1:\(server.port)/")

        var openAIEvents = 0
        var openAIText = ""
        for try await piece in AIClient.shared.stream(.openAI, model: "gpt-test", system: "s", messages: [AIMessage(role: .user, text: "hi")], key: "sk-testkey12345") {
            openAIEvents += 1
            openAIText += piece
        }
        let expectedOpenAI = (0..<300).map { "\($0 % 10)" }.joined()
        XCTAssertEqual(openAIText, expectedOpenAI)
        XCTAssertLessThan(openAIEvents, 300)

        var anthText = ""
        for try await piece in AIClient.shared.stream(.anthropic, model: "claude-test", system: "s", messages: [AIMessage(role: .user, text: "hi")], key: "sk-testkey12345") {
            anthText += piece
        }
        XCTAssertEqual(anthText, "Anthropic 🚀OK")

        var gemText = ""
        for try await piece in AIClient.shared.stream(.gemini, model: "gemini-test", system: "s", messages: [AIMessage(role: .user, text: "hi")], key: "AIzaTestKey123456") {
            gemText += piece
        }
        XCTAssertEqual(gemText, "Gemini OK")

        AIProvider.mock = URL(string: "http://127.0.0.1:\(server.port)/redirect/")
        do {
            for try await _ in AIClient.shared.stream(.openAI, model: "gpt-test", system: "s", messages: [AIMessage(role: .user, text: "hi")], key: "sk-testkey12345") {}
            XCTFail("Expected 302 redirect refusal")
        } catch let error as AIError {
            if case .http(let status, _) = error {
                XCTAssertEqual(status, 302)
            } else {
                XCTFail("Expected AIError.http(302), got \(error)")
            }
        }

        AIProvider.mock = URL(string: "http://127.0.0.1:\(server.port)/slow/")
        let stream = AIClient.shared.stream(.openAI, model: "gpt-test", system: "s", messages: [AIMessage(role: .user, text: "hi")], key: "sk-testkey12345")
        let consumer = Task<String, Error> {
            var got = ""
            for try await piece in stream {
                got += piece
                if got.contains("first") { break }
            }
            return got
        }
        let firstChunk = try await consumer.value
        XCTAssertTrue(firstChunk.hasPrefix("first"))
    }

    // MARK: - AIEngine NDJSON & AIDownload

    func testAIEngineNDJSONParserChunkBoundaries() {
        var parser = AIEngine.NDJSONParser()
        let raw = [
            "{\"ready\":true}\n",
            "{\"id\":1,\"piece\":\"Hel\"}\r\n",
            "{\"id\":1,\"piece\":\"lo 🌍\"}\n",
            "{\"id\":1,\"done\":true}\n",
        ].joined()
        let data = Data(raw.utf8)
        var all: [AIEngine.NDJSONMessage] = []
        var i = 0
        while i < data.count {
            let end = min(i + 3, data.count)
            all.append(contentsOf: parser.feed(Data(data[i..<end])))
            i = end
        }
        XCTAssertEqual(all.count, 4)
        XCTAssertEqual(all[0].ready, true)
        XCTAssertEqual(all[1].piece, "Hel")
        XCTAssertEqual(all[2].piece, "lo 🌍")
        XCTAssertEqual(all[3].done, true)
    }

    private final class ChunkedDownloadProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var payload = Data()
        nonisolated(unsafe) static var chunkSize = 1024

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "aidownload-opt-test.invalid"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let url = request.url,
                  let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let data = Self.payload
            let step = Self.chunkSize
            var offset = 0
            while offset < data.count {
                let end = min(offset + step, data.count)
                client?.urlProtocol(self, didLoad: Data(data[offset..<end]))
                offset = end
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    @MainActor
    func testAIDownloadSinglePassSHA256AndProgressThrottling() async throws {
        var payload = Data(count: 256 * 1024)
        for i in 0..<payload.count { payload[i] = UInt8(truncatingIfNeeded: i * 31 + 7) }
        let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        ChunkedDownloadProtocol.payload = payload
        ChunkedDownloadProtocol.chunkSize = 1024

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ChunkedDownloadProtocol.self]
        let url = URL(string: "https://aidownload-opt-test.invalid/model.gguf")!

        var reports = 0
        var lastDone = 0.0
        let downloaded = try await AIDownload.fetch(url, size: Int64(payload.count), sha256: digest, configuration: config) { done in
            reports += 1
            lastDone = done
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }
        XCTAssertEqual(try Data(contentsOf: downloaded), payload)
        XCTAssertLessThan(reports, 256)
        XCTAssertGreaterThan(reports, 0)
        XCTAssertEqual(lastDone, 1.0, accuracy: 0.01)

        do {
            _ = try await AIDownload.fetch(url, size: Int64(payload.count), sha256: String(repeating: "0", count: 64), configuration: config) { _ in }
            XCTFail("Expected hash mismatch failure")
        } catch is AIDownload.Failure {
        }
    }

    // MARK: - AgentControl Framing, BlackedOut & Outline

    func testAgentControlLargeFrameFraming() {
        var buf = Data()
        var expectedCount = 0
        for i in 0..<200 {
            let line = "{\"do\":\"ping\",\"n\":\(i),\"pad\":\"\(String(repeating: "a", count: 120))\"}\n"
            buf.append(Data(line.utf8))
            expectedCount += 1
        }
        let big = "{\"do\":\"big\",\"data\":\"\(String(repeating: "Z", count: 400_000))\"}\n"
        let bigData = Data(big.utf8)
        let splitAt = bigData.count / 2
        buf.append(Data(bigData[0..<splitAt]))

        let firstBatch = AgentControl.extractFrames(from: &buf)
        XCTAssertEqual(firstBatch.count, expectedCount)
        XCTAssertEqual(buf.count, splitAt)

        buf.append(Data(bigData[splitAt...]))
        let secondBatch = AgentControl.extractFrames(from: &buf)
        XCTAssertEqual(secondBatch.count, 1)
        XCTAssertEqual(secondBatch[0].count, bigData.count - 1)
        XCTAssertTrue(buf.isEmpty)
    }

    @MainActor
    func testAgentControlBlackedOutPixelAccuracy() throws {
        let width = 200
        let height = 100
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return XCTFail("Could not create bitmap") }
        rep.size = NSSize(width: 100, height: 50)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: 100, height: 50).fill()
        NSGraphicsContext.restoreGraphicsState()

        let png = try XCTUnwrap(AgentControl.blackedOut(rep, boxes: [[10, 15, 25, 10]], scale: 2.0))
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertEqual(decoded.pixelsWide, width)
        XCTAssertEqual(decoded.pixelsHigh, height)

        let inside = try XCTUnwrap(decoded.colorAt(x: 40, y: 40)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(inside.redComponent, 0.05)
        XCTAssertLessThan(inside.greenComponent, 0.05)
        XCTAssertLessThan(inside.blueComponent, 0.05)

        let outside = try XCTUnwrap(decoded.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(outside.redComponent, 0.95)
        XCTAssertGreaterThan(outside.greenComponent, 0.95)
        XCTAssertGreaterThan(outside.blueComponent, 0.95)
    }

    func testAgentControlReplaceOutlineMarks() {
        let mark = "ab12cd34:"
        let input = "[\u{1}\(mark)7\u{2}] button \"Send\"\n[\u{1}\(mark)42\u{2}]link\n[\u{1}\(mark)bad\u{2}] keep"
        let ownOut = AgentControl.replaceOutlineMarks(in: input, mark: mark, handle: "p1", snap: 3, own: true)
        XCTAssertEqual(ownOut, "[p1.s3.e7] button \"Send\"\n[p1.s3.e42] link\n[\u{1}\(mark)bad\u{2}] keep")

        let readOnlyOut = AgentControl.replaceOutlineMarks(in: input, mark: mark, handle: "p1", snap: 3, own: false)
        XCTAssertEqual(readOnlyOut, "button \"Send\"\nlink\n[\u{1}\(mark)bad\u{2}] keep")
    }

    // MARK: - Sync Idle-Skip & Self-Write Suppression

    @MainActor
    func testSyncIdleSkipAndRemoteChangeWakeup() async throws {
        let sync = Sync.shared
        let priorFolder = sync.folder
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("search-sync-opt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            sync.turnOff()
            if let priorFolder { sync.turnOn(priorFolder) }
            try? FileManager.default.removeItem(at: dir)
        }

        sync.turnOn(dir)
        await sync.runPass()
        let fullAfterFirst = sync.fullPassesCount
        let skippedAfterFirst = sync.skippedPassesCount
        XCTAssertGreaterThan(fullAfterFirst, 0)

        await sync.runPass()
        XCTAssertEqual(sync.fullPassesCount, fullAfterFirst)
        XCTAssertGreaterThan(sync.skippedPassesCount, skippedAfterFirst)

        let peerFolder = dir.appendingPathComponent(Sync.inside, isDirectory: true).appendingPathComponent("app", isDirectory: true)
        let peerFile = SyncFile(format: SyncMerge.format, device: "peer-mac", name: "Peer Mac", scope: "app",
                                written: Date().timeIntervalSince1970, items: [:])
        let peerData = try XCTUnwrap(SyncMerge.encode(peerFile))
        try peerData.write(to: peerFolder.appendingPathComponent("peer-mac.json"), options: .atomic)

        let fullBeforePeer = sync.fullPassesCount
        await sync.runPass()
        XCTAssertGreaterThan(sync.fullPassesCount, fullBeforePeer)
        XCTAssertTrue(sync.others.contains("Peer Mac"))
    }

    // MARK: - ICloudSync Multi-Part Bookmarks & Activation Cooldown

    private final class MockICloudEngine: ICloudEngine {
        weak var sync: ICloudSync?
        var fetches = 0
        var saved: [String] = []
        var deleted: [String] = []

        func save(_ keys: [String]) { saved += keys }
        func delete(_ keys: [String]) { deleted += keys }
        func fetch() async throws { fetches += 1 }
        func send() async throws {}
        func eraseZone() async throws {}
        func account() async -> ICloudSync.Account { .signedIn }
        func close() {}
    }

    private final class MockICloudLocal: ICloudLocal {
        var deviceName = "Test Mac"
        var spaceList: [Space] = [Space.first()]
        var marks: [Bookmark] = []
        var bookmarkAdoptCount = 0
        var spacesOn = true
        var homeID = Space.firstID

        func openTabs() -> [DeviceTabs.Page] { [] }
        func spaces() -> [Space] { spaceList }
        func adopt(spaces: [Space], removing: Bool) { spaceList = spaces }
        func pins(_ space: UUID) -> [PinDef] { [] }
        func adopt(pins: [PinDef], space: UUID) {}
        func pinFolders(_ space: UUID) -> [PinFolder] { [] }
        func adopt(pinFolders: [PinFolder], space: UUID) {}
        func bookmarks() -> [Bookmark] { marks }
        func backUpBookmarks(_ bookmarks: [Bookmark], lost: Int) throws {}
        func adopt(bookmarks: [Bookmark]) { marks = bookmarks; bookmarkAdoptCount += 1 }
        func settings() -> SharedSettings { SharedSettings(engine: "google", custom: "", suggest: "", look: "system") }
        func adopt(settings: SharedSettings) {}
        func home() -> UUID { homeID }
        func take(home space: UUID) { homeID = space }
    }

    private func makeLargeBookmarks(_ total: Int) -> [Bookmark] {
        let perFolder = 250
        let kids = (0..<(total / perFolder)).map { f in
            Bookmark.folder("Folder \(f)", (0..<perFolder).map { n in
                Bookmark.site("Bookmark entry \(f)-\(n) for sync batching test",
                              URL(string: "https://example.com/section-\(f)/article-slug-\(n)?ref=\(n)")!)
            })
        }
        return [Bookmark.folder("Imported", kids)]
    }

    @MainActor
    func testICloudSyncActiveRefreshCooldownAndMultiPartBatchAdopt() async throws {
        let suite = "icloud-opt-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let mac = MockICloudLocal()
        let engine = MockICloudEngine()
        let sync = ICloudSync(local: mac, defaults: defaults, file: nil, available: true) { owner, _ in
            engine.sync = owner
            return engine
        }
        engine.sync = sync
        sync.activeRefreshInterval = 30
        sync.turnOn()
        await sync.join()
        defer { sync.turnOff() }

        XCTAssertTrue(sync.joined)
        let fetchesAfterJoin = engine.fetches
        for _ in 0..<5 {
            NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        }
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(engine.fetches, fetchesAfterJoin)

        let tree = makeLargeBookmarks(6000)
        let whole = try XCTUnwrap(ICloudMerge.outgoing(tree, over: nil, shape: .bookmarks))
        let parts = ICloudMerge.splitBookmarks(whole)
        XCTAssertGreaterThan(parts.count, 1)
        for part in parts { XCTAssertLessThanOrEqual(part.count, ICloudMerge.recordBudget) }
        XCTAssertEqual(ICloudMerge.joinBookmarks(parts), whole)

        let stamp = Date().addingTimeInterval(10)
        let batch = parts.enumerated().map { idx, data in
            (ICloudMerge.bookmarksKey(idx + 1), data, stamp, Data())
        }
        mac.bookmarkAdoptCount = 0
        sync.fetched(batch, gone: [])
        XCTAssertEqual(mac.bookmarkAdoptCount, 1)
        XCTAssertEqual(mac.marks, tree)
    }

    // MARK: - Translate Shared Cache & Private Isolation

    @MainActor
    func testTranslateSharedCacheAndPrivateTabIsolation() async throws {
        setenv("SEARCH_TRANSLATE_FAKE", "1", 1)
        _ = NSApplication.shared
        PageTranslator.clearSharedCache()

        let html = """
        <html><body>
        <p>Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.</p>
        <p>Le musée est ouvert tous les jours sauf le mardi.</p>
        <script>window.optReady = true</script>
        </body></html>
        """

        func makeLoadedTab(shy: Bool, customHTML: String = html) async throws -> Tab {
            let cfg = WKWebViewConfiguration()
            cfg.websiteDataStore = shy ? .nonPersistent() : .default()
            let tab = Tab(shy: shy, configuration: cfg)
            tab.web.loadHTMLString(customHTML, baseURL: URL(string: "https://translate-opt.invalid/"))
            for _ in 0..<200 {
                if (try? await tab.web.evaluateJavaScript("window.optReady")) as? Bool == true { return tab }
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTFail("Timed out loading tab")
            throw CancellationError()
        }

        let tab1 = try await makeLoadedTab(shy: false)
        let t1 = try XCTUnwrap(PageTranslator.start(tab1, to: Locale.Language(identifier: "en")))
        for _ in 0..<200 where tab1.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tab1.translation?.phase, .done)
        XCTAssertGreaterThan(t1.report["requests"] as? Int ?? 0, 0)
        let cacheAfterFirst = PageTranslator.sharedCacheCount
        XCTAssertGreaterThan(cacheAfterFirst, 0)
        tab1.translationGone(sleeping: false)

        let tab2 = try await makeLoadedTab(shy: false)
        let t2 = try XCTUnwrap(PageTranslator.start(tab2, to: Locale.Language(identifier: "en")))
        for _ in 0..<200 where tab2.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(tab2.translation?.phase, .done)
        XCTAssertEqual(t2.report["requests"] as? Int ?? -1, 0)
        XCTAssertGreaterThan(t2.report["cached"] as? Int ?? 0, 0)
        tab2.translationGone(sleeping: false)

        let privateHTML = """
        <html><body>
        <p>Bonjour à tous, voici la page d'accueil du musée du Louvre à Paris.</p>
        <p>Phrase secrète uniquement dans un onglet privé confidentiel.</p>
        <script>window.optReady = true</script>
        </body></html>
        """
        let shyTab = try await makeLoadedTab(shy: true, customHTML: privateHTML)
        let tShy = try XCTUnwrap(PageTranslator.start(shyTab, to: Locale.Language(identifier: "en")))
        for _ in 0..<200 where shyTab.translation?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(shyTab.translation?.phase, .done)
        XCTAssertGreaterThan(tShy.report["requests"] as? Int ?? 0, 0)
        XCTAssertEqual(PageTranslator.sharedCacheCount, cacheAfterFirst)
        shyTab.translationGone(sleeping: false)

        PageTranslator.clearSharedCache()
        XCTAssertEqual(PageTranslator.sharedCacheCount, 0)
    }

    // MARK: - IPhoneAskWatch Observer Cleanup

    @MainActor
    func testIPhoneAskWatchUnsubscribesAfterDismissOrJoin() async throws {
        let suite = "iphoneask-watch-opt-\(UUID().uuidString)"
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }

        let watch = IPhoneAskWatch(store: store)
        XCTAssertTrue(watch.open)
        XCTAssertTrue(watch.isWatching)

        IPhoneAsk.dismiss(store)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(watch.open)
        XCTAssertFalse(watch.isWatching)

        let suite2 = "iphoneask-watch-opt-joined-\(UUID().uuidString)"
        let store2 = try XCTUnwrap(UserDefaults(suiteName: suite2))
        defer { store2.removePersistentDomain(forName: suite2) }
        OptIn.remember(.iPhoneBeta, in: store2)
        let watch2 = IPhoneAskWatch(store: store2)
        XCTAssertFalse(watch2.open)
        XCTAssertFalse(watch2.isWatching)
    }

    @MainActor
    func testPageScriptsCheckObserverMatchesImmediateAndMutation() async throws {
        final class NavDone: NSObject, WKNavigationDelegate {
            var done: (() -> Void)?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                done?()
                done = nil
            }
        }
        let html = """
        <!doctype html><html><body><p id="msg">Hello Ada</p><div id="late"></div></body></html>
        """
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 600, height: 400), configuration: config)
        let nav = NavDone()
        web.navigationDelegate = nav
        await withCheckedContinuation { cont in
            nav.done = { cont.resume() }
            web.loadHTMLString(html, baseURL: URL(string: "https://observer.example.test/"))
        }

        let rawImmediate = try await web.callAsyncJavaScript(
            PageScripts.checkObserver(["text": "Hello Ada"]),
            arguments: ["cap": 1000],
            in: nil,
            contentWorld: Web.world
        )
        let immediate = try XCTUnwrap(rawImmediate as? String, "unexpected immediate result: \(String(describing: rawImmediate))")
        let immData = try XCTUnwrap(immediate.data(using: .utf8))
        let immObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: immData) as? [String: Any])
        XCTAssertEqual(immObj["met"] as? Bool, true)

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(80))
            _ = try? await web.evaluateJavaScript("document.getElementById('late').textContent = 'Arrived Now';", in: nil, contentWorld: Web.world)
        }
        let rawMutated = try await web.callAsyncJavaScript(
            PageScripts.checkObserver(["text": "Arrived Now"]),
            arguments: ["cap": 2000],
            in: nil,
            contentWorld: Web.world
        )
        let mutated = try XCTUnwrap(rawMutated as? String, "unexpected mutated result: \(String(describing: rawMutated))")
        let mutData = try XCTUnwrap(mutated.data(using: .utf8))
        let mutObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: mutData) as? [String: Any])
        XCTAssertEqual(mutObj["met"] as? Bool, true)
    }
}
