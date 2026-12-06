import CryptoKit
import Darwin
import Foundation

/// Dedicated loopback POSIX BSD-socket server for deterministic network
/// performance benchmarks (`NetworkSpeedBenchTests`).
///
/// Separate from `LocalDownloadServer` and `LocalPageServer` so existing
/// functional tests keep their exact pacing and `Connection: close` semantics.
final class LocalNetBenchServer: @unchecked Sendable {
    struct Metrics: Equatable, Sendable {
        var tcpAccepts: Int = 0
        var httpRequests: Int = 0
        var bytesSent: Int64 = 0
        var bytesReceived: Int64 = 0
        var status304Count: Int = 0
        var wsFramesSent: Int = 0
        var wsFramesReceived: Int = 0
    }

    struct Request: Sendable {
        let method: String
        let target: String
        let path: String
        let query: [String: String]
        let version: String
        let headers: [String: String]
        let body: Data
    }

    struct StaticResponse: Sendable {
        var status: String = "200 OK"
        var contentType: String = "application/octet-stream"
        var body: Data
        var etag: String? = nil
        var lastModified: String? = nil
        var headers: [String: String] = [:]
        var delayMs: Double? = nil
        var closeConnection: Bool = false
    }

    struct BinaryStream: Sendable {
        var contentType: String = "application/octet-stream"
        var payload: Data
        var chunkSize: Int = 64 * 1024
        var chunkDelayUs: UInt32 = 0
        var etag: String? = nil
        var delayMs: Double? = nil
    }

    enum SSEFormat: Sendable {
        case openAI
        case anthropic
        case gemini
    }

    enum SSEFraming: Sendable {
        case onePerWrite
        case coalesced(Int)
        case splitBoundary
    }

    struct SSEStream: Sendable {
        var format: SSEFormat
        var tokenCount: Int
        var framing: SSEFraming
        var delayMs: Double? = nil
    }

    enum WebSocketMode: Sendable {
        case echo
        case burst(count: Int, size: Int, binary: Bool, waitForTrigger: Bool = false)
    }

    enum Route: Sendable {
        case fixed(StaticResponse)
        case binary(BinaryStream)
        case sse(SSEStream)
        case webSocket(WebSocketMode)
        case dynamic(@Sendable (Request) -> StaticResponse)
    }

    let port: UInt16
    let acceptDelayMs: Double
    let responseDelayMs: Double

    private let listener: Int32
    private let source: DispatchSourceRead
    private let acceptQueue: DispatchQueue
    private let clientsQueue: DispatchQueue
    private let lock = NSLock()
    private var routes: [String: Route]
    private var activeClients: Set<Int32> = []
    private var stopped = false
    private var counters = Metrics()

    init(
        routes: [String: Route] = [:],
        acceptDelayMs: Double = 0,
        responseDelayMs: Double = 0
    ) throws {
        self.routes = routes
        self.acceptDelayMs = acceptDelayMs
        self.responseDelayMs = responseDelayMs

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Self.posixError("socket") }
        self.listener = fd

        var reuse: Int32 = 1
        _ = withUnsafePointer(to: &reuse) {
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, $0, socklen_t(MemoryLayout<Int32>.size))
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 128) == 0 else {
            Darwin.close(fd)
            throw Self.posixError("bind/listen")
        }

        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            Darwin.close(fd)
            throw Self.posixError("getsockname")
        }
        let assignedPort = UInt16(bigEndian: actual.sin_port)
        self.port = assignedPort
        self.acceptQueue = DispatchQueue(label: "search.netbench.accept.\(assignedPort)")
        self.clientsQueue = DispatchQueue(label: "search.netbench.clients.\(assignedPort)", attributes: .concurrent)

        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        self.source = readSource
        readSource.setEventHandler { [weak self] in self?.acceptOne() }
        readSource.resume()
    }

    deinit {
        stop()
    }

    var baseURL: URL {
        URL(string: "http://127.0.0.1:\(port)")!
    }

    func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func wsURL(_ path: String) -> URL {
        URL(string: "ws://127.0.0.1:\(port)\(path)")!
    }

    func setRoute(_ path: String, _ route: Route) {
        lock.lock()
        routes[path] = route
        lock.unlock()
    }

    var metrics: Metrics {
        lock.lock()
        defer { lock.unlock() }
        return counters
    }

    func resetMetrics() {
        lock.lock()
        counters = Metrics()
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let first = !stopped
        stopped = true
        let openClients = activeClients
        lock.unlock()
        guard first else { return }

        source.cancel()
        _ = Darwin.shutdown(listener, SHUT_RDWR)
        Darwin.close(listener)
        for fd in openClients {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    // MARK: - Accept & Client Lifecycle

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func acceptOne() {
        guard !isStopped() else { return }
        let client = Darwin.accept(listener, nil, nil)
        guard client >= 0 else { return }

        var one: Int32 = 1
        _ = withUnsafePointer(to: &one) {
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, $0, socklen_t(MemoryLayout<Int32>.size))
        }
        _ = withUnsafePointer(to: &one) {
            setsockopt(client, IPPROTO_TCP, TCP_NODELAY, $0, socklen_t(MemoryLayout<Int32>.size))
        }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = withUnsafePointer(to: &timeout) {
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &timeout) {
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, $0, socklen_t(MemoryLayout<timeval>.size))
        }

        lock.lock()
        if stopped {
            lock.unlock()
            Darwin.close(client)
            return
        }
        activeClients.insert(client)
        counters.tcpAccepts += 1
        lock.unlock()

        clientsQueue.async { [weak self] in
            self?.serveClient(client)
        }
    }

    private func serveClient(_ client: Int32) {
        defer {
            lock.lock()
            activeClients.remove(client)
            lock.unlock()
            _ = Darwin.shutdown(client, SHUT_RDWR)
            Darwin.close(client)
        }

        if acceptDelayMs > 0 {
            Self.sleepMs(acceptDelayMs)
            if isStopped() { return }
        }

        var buffer = Data()
        buffer.reserveCapacity(16 * 1024)
        var scratch = [UInt8](repeating: 0, count: 16 * 1024)
        var requestsOnConn = 0
        let maxRequestsPerConn = 1000

        while !isStopped(), requestsOnConn < maxRequestsPerConn {
            guard let request = readHTTPRequest(from: client, buffer: &buffer, scratch: &scratch) else {
                return
            }
            requestsOnConn += 1

            lock.lock()
            counters.httpRequests += 1
            let route = routes[request.path]
            lock.unlock()

            let clientConnection = request.headers["connection"]?.lowercased() ?? ""
            let isHTTP10 = request.version.hasPrefix("HTTP/1.0")
            let clientWantsKeepAlive = isHTTP10
                ? clientConnection.contains("keep-alive")
                : !clientConnection.contains("close")
            let allowKeepAlive = clientWantsKeepAlive && (requestsOnConn < maxRequestsPerConn)

            guard let route else {
                let notFound = StaticResponse(
                    status: "404 Not Found",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("Not Found".utf8)
                )
                guard sendStatic(notFound, for: request, on: client, keepAlive: allowKeepAlive) else { return }
                if !allowKeepAlive { return }
                continue
            }

            switch route {
            case .fixed(let resp):
                let keep = allowKeepAlive && !resp.closeConnection
                guard sendStatic(resp, for: request, on: client, keepAlive: keep) else { return }
                if !keep { return }

            case .dynamic(let handler):
                let resp = handler(request)
                let keep = allowKeepAlive && !resp.closeConnection
                guard sendStatic(resp, for: request, on: client, keepAlive: keep) else { return }
                if !keep { return }

            case .binary(let stream):
                guard sendBinary(stream, for: request, on: client, keepAlive: allowKeepAlive) else { return }
                if !allowKeepAlive { return }

            case .sse(let sse):
                guard sendSSE(sse, on: client, keepAlive: allowKeepAlive) else { return }
                if !allowKeepAlive { return }

            case .webSocket(let mode):
                serveWebSocket(mode, request: request, on: client, initialBuffer: buffer)
                return
            }
        }
    }

    // MARK: - HTTP/1.1 Request Reader (with Body Draining)

    private func readHTTPRequest(
        from client: Int32,
        buffer: inout Data,
        scratch: inout [UInt8]
    ) -> Request? {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        var headerEnd: Range<Data.Index>?

        while headerEnd == nil {
            if let found = buffer.range(of: delimiter) {
                headerEnd = found
                break
            }
            if buffer.count > 128 * 1024 { return nil }
            let n = Darwin.recv(client, &scratch, scratch.count, 0)
            guard n > 0 else { return nil }
            addBytesReceived(Int64(n))
            buffer.append(contentsOf: scratch.prefix(n))
        }

        guard let headerRange = headerEnd else { return nil }
        let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
        buffer.removeSubrange(buffer.startIndex..<headerRange.upperBound)

        guard let headerText = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0])
        let target = String(parts[1])
        let version = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"

        var headers: [String: String] = [:]
        headers.reserveCapacity(lines.count)
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[key] {
                headers[key] = existing + ", " + val
            } else {
                headers[key] = val
            }
        }

        // Drain request body cleanly so keep-alive stays aligned.
        var body = Data()
        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            guard let drained = readChunkedBody(from: client, buffer: &buffer, scratch: &scratch) else {
                return nil
            }
            body = drained
        } else if let clText = headers["content-length"], let cl = Int(clText), cl > 0 {
            if cl > 32 * 1024 * 1024 { return nil }
            while buffer.count < cl {
                let n = Darwin.recv(client, &scratch, scratch.count, 0)
                guard n > 0 else { return nil }
                addBytesReceived(Int64(n))
                buffer.append(contentsOf: scratch.prefix(n))
            }
            body = buffer.subdata(in: buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: cl))
            buffer.removeSubrange(buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: cl))
        }

        let comps = URLComponents(string: "http://127.0.0.1\(target)")
        let path = comps?.path ?? target
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }

        return Request(
            method: method,
            target: target,
            path: path,
            query: query,
            version: version,
            headers: headers,
            body: body
        )
    }

    private func readChunkedBody(
        from client: Int32,
        buffer: inout Data,
        scratch: inout [UInt8]
    ) -> Data? {
        let crlf = Data([0x0D, 0x0A])
        var out = Data()
        while true {
            while buffer.range(of: crlf) == nil {
                let n = Darwin.recv(client, &scratch, scratch.count, 0)
                guard n > 0 else { return nil }
                addBytesReceived(Int64(n))
                buffer.append(contentsOf: scratch.prefix(n))
            }
            guard let lineRange = buffer.range(of: crlf) else { return nil }
            let sizeLine = String(decoding: buffer[buffer.startIndex..<lineRange.lowerBound], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex..<lineRange.upperBound)
            let hexPart = sizeLine.split(separator: ";").first.map(String.init) ?? ""
            guard let chunkSize = Int(hexPart.trimmingCharacters(in: .whitespaces), radix: 16) else { return nil }
            if chunkSize == 0 {
                // Consume trailing CRLF (and optional trailer headers ending in \r\n).
                if buffer.starts(with: crlf) {
                    buffer.removeFirst(2)
                } else {
                    while buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) == nil {
                        if buffer.starts(with: crlf) {
                            buffer.removeFirst(2)
                            break
                        }
                        let n = Darwin.recv(client, &scratch, scratch.count, 0)
                        guard n > 0 else { return out }
                        addBytesReceived(Int64(n))
                        buffer.append(contentsOf: scratch.prefix(n))
                    }
                    if let end = buffer.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) {
                        buffer.removeSubrange(buffer.startIndex..<end.upperBound)
                    }
                }
                return out
            }
            let needed = chunkSize + 2
            while buffer.count < needed {
                let n = Darwin.recv(client, &scratch, scratch.count, 0)
                guard n > 0 else { return nil }
                addBytesReceived(Int64(n))
                buffer.append(contentsOf: scratch.prefix(n))
            }
            out.append(buffer.subdata(in: buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: chunkSize)))
            buffer.removeSubrange(buffer.startIndex..<buffer.index(buffer.startIndex, offsetBy: needed))
        }
    }

    // MARK: - Static & Conditional 304 Responses

    private func matchesConditional(
        request: Request,
        etag: String?,
        lastModified: String?
    ) -> Bool {
        if let etag, let inm = request.headers["if-none-match"] {
            let normalizedEtag = Self.stripWeak(etag)
            for candidate in inm.split(separator: ",") {
                let trimmed = candidate.trimmingCharacters(in: .whitespaces)
                if trimmed == "*" || Self.stripWeak(trimmed) == normalizedEtag {
                    return true
                }
            }
        }
        if let lastModified, let ims = request.headers["if-modified-since"] {
            if ims.trimmingCharacters(in: .whitespaces) == lastModified.trimmingCharacters(in: .whitespaces) {
                return true
            }
        }
        return false
    }

    private static func stripWeak(_ tag: String) -> String {
        let trimmed = tag.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("W/") || trimmed.hasPrefix("w/") {
            return String(trimmed.dropFirst(2))
        }
        return trimmed
    }

    private func sendStatic(
        _ response: StaticResponse,
        for request: Request,
        on client: Int32,
        keepAlive: Bool
    ) -> Bool {
        let delay = response.delayMs ?? responseDelayMs
        if delay > 0 { Self.sleepMs(delay) }

        let connectionHeader = keepAlive
            ? "Connection: keep-alive\r\nKeep-Alive: timeout=30, max=1000\r\n"
            : "Connection: close\r\n"

        if matchesConditional(request: request, etag: response.etag, lastModified: response.lastModified) {
            lock.lock()
            counters.status304Count += 1
            lock.unlock()

            var head = "HTTP/1.1 304 Not Modified\r\n"
            if let etag = response.etag { head += "ETag: \(etag)\r\n" }
            if let lm = response.lastModified { head += "Last-Modified: \(lm)\r\n" }
            head += "Content-Length: 0\r\n"
            head += connectionHeader
            head += "\r\n"
            return sendAll(client, Data(head.utf8))
        }

        let isHead = request.method.uppercased() == "HEAD"
        var head = "HTTP/1.1 \(response.status)\r\n"
        head += "Content-Type: \(response.contentType)\r\n"
        if let etag = response.etag { head += "ETag: \(etag)\r\n" }
        if let lm = response.lastModified { head += "Last-Modified: \(lm)\r\n" }
        for (k, v) in response.headers {
            head += "\(k): \(v)\r\n"
        }
        head += "Content-Length: \(response.body.count)\r\n"
        head += connectionHeader
        head += "\r\n"

        let headData = Data(head.utf8)
        if isHead {
            return sendAll(client, headData)
        }
        if response.body.count <= 64 * 1024 {
            var combined = Data()
            combined.reserveCapacity(headData.count + response.body.count)
            combined.append(headData)
            combined.append(response.body)
            return sendAll(client, combined)
        }
        guard sendAll(client, headData) else { return false }
        return sendZeroCopy(client, data: response.body, range: 0..<response.body.count, chunkSize: 64 * 1024, chunkDelayUs: 0)
    }

    // MARK: - Zero-Copy Binary Stream (with Range / 206)

    private func sendBinary(
        _ stream: BinaryStream,
        for request: Request,
        on client: Int32,
        keepAlive: Bool
    ) -> Bool {
        let delay = stream.delayMs ?? responseDelayMs
        if delay > 0 { Self.sleepMs(delay) }

        let connectionHeader = keepAlive
            ? "Connection: keep-alive\r\nKeep-Alive: timeout=30, max=1000\r\n"
            : "Connection: close\r\n"

        let total = stream.payload.count
        var range = 0..<total
        var status = "200 OK"
        var extra = "Accept-Ranges: bytes\r\n"

        if let rangeHeader = request.headers["range"],
           let parsed = Self.parseRange(rangeHeader, total: total) {
            range = parsed
            status = "206 Partial Content"
            extra += "Content-Range: bytes \(parsed.lowerBound)-\(parsed.upperBound - 1)/\(total)\r\n"
        }

        var head = "HTTP/1.1 \(status)\r\n"
        head += "Content-Type: \(stream.contentType)\r\n"
        if let etag = stream.etag { head += "ETag: \(etag)\r\n" }
        head += extra
        head += "Content-Length: \(range.count)\r\n"
        head += connectionHeader
        head += "\r\n"

        guard sendAll(client, Data(head.utf8)) else { return false }
        if request.method.uppercased() == "HEAD" { return true }
        return sendZeroCopy(
            client,
            data: stream.payload,
            range: range,
            chunkSize: max(1024, stream.chunkSize),
            chunkDelayUs: stream.chunkDelayUs
        )
    }

    private static func parseRange(_ header: String, total: Int) -> Range<Int>? {
        guard total > 0, header.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = header.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        guard let start = Int(parts[0]), start >= 0, start < total else { return nil }
        let end: Int
        if parts[1].isEmpty {
            end = total - 1
        } else if let parsedEnd = Int(parts[1]) {
            end = min(parsedEnd, total - 1)
        } else {
            return nil
        }
        guard start <= end else { return nil }
        return start..<(end + 1)
    }

    // MARK: - Chunked SSE Streaming (OpenAI / Anthropic / Gemini)

    private func sendSSE(
        _ sse: SSEStream,
        on client: Int32,
        keepAlive: Bool
    ) -> Bool {
        let delay = sse.delayMs ?? responseDelayMs
        if delay > 0 { Self.sleepMs(delay) }

        let connectionHeader = keepAlive
            ? "Connection: keep-alive\r\nKeep-Alive: timeout=30, max=1000\r\n"
            : "Connection: close\r\n"
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: text/event-stream; charset=utf-8\r\n"
            + "Cache-Control: no-cache\r\n"
            + "Transfer-Encoding: chunked\r\n"
            + connectionHeader
            + "\r\n"
        guard sendAll(client, Data(head.utf8)) else { return false }

        func sendChunk(_ bytes: Data) -> Bool {
            guard !bytes.isEmpty else { return true }
            let prefix = Data("\(String(bytes.count, radix: 16))\r\n".utf8)
            var frame = Data()
            frame.reserveCapacity(prefix.count + bytes.count + 2)
            frame.append(prefix)
            frame.append(bytes)
            frame.append(contentsOf: [0x0D, 0x0A])
            return sendAll(client, frame)
        }

        let includeUnicode = {
            if case .splitBoundary = sse.framing { return true }
            return false
        }()

        switch sse.framing {
        case .onePerWrite:
            for i in 0..<sse.tokenCount {
                let event = Self.sseEvent(format: sse.format, index: i, unicode: false)
                guard sendChunk(Data(event.utf8)) else { return false }
            }
            if let done = Self.sseDoneEvent(format: sse.format) {
                guard sendChunk(Data(done.utf8)) else { return false }
            }

        case .coalesced(let targetSize):
            let flushAt = max(256, targetSize)
            var batch = Data()
            batch.reserveCapacity(flushAt + 256)
            for i in 0..<sse.tokenCount {
                let event = Self.sseEvent(format: sse.format, index: i, unicode: false)
                batch.append(contentsOf: event.utf8)
                if batch.count >= flushAt {
                    guard sendChunk(batch) else { return false }
                    batch.removeAll(keepingCapacity: true)
                }
            }
            if let done = Self.sseDoneEvent(format: sse.format) {
                batch.append(contentsOf: done.utf8)
            }
            if !batch.isEmpty {
                guard sendChunk(batch) else { return false }
            }

        case .splitBoundary:
            // Build full payload with multibyte UTF-8 tokens and slice at awkward
            // odd byte boundaries so UTF-8 code points and `\n\n` delimiters split across writes.
            var full = Data()
            full.reserveCapacity(sse.tokenCount * 88)
            for i in 0..<sse.tokenCount {
                let event = Self.sseEvent(format: sse.format, index: i, unicode: includeUnicode)
                full.append(contentsOf: event.utf8)
            }
            if let done = Self.sseDoneEvent(format: sse.format) {
                full.append(contentsOf: done.utf8)
            }
            var offset = 0
            let strideSize = 97 // prime chunk size guarantees splits across UTF-8 & \n boundaries
            while offset < full.count {
                let end = min(offset + strideSize, full.count)
                let slice = full.subdata(in: offset..<end)
                guard sendChunk(slice) else { return false }
                offset = end
            }
        }

        // Chunked stream terminator keeps the TCP connection reusable for keep-alive!
        return sendAll(client, Data("0\r\n\r\n".utf8))
    }

    private static func sseEvent(format: SSEFormat, index: Int, unicode: Bool) -> String {
        let piece = unicode ? "tok_\(index) — 語 " : "tok_\(index) "
        switch format {
        case .openAI:
            return "data: {\"choices\":[{\"delta\":{\"content\":\"\(piece)\"}}]}\n\n"
        case .anthropic:
            return "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"\(piece)\"}}\n\n"
        case .gemini:
            return "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"\(piece)\"}]}}]}\n\n"
        }
    }

    private static func sseDoneEvent(format: SSEFormat) -> String? {
        switch format {
        case .openAI:
            return "data: [DONE]\n\n"
        case .anthropic:
            return "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
        case .gemini:
            return nil
        }
    }

    // MARK: - RFC 6455 WebSocket

    private func serveWebSocket(
        _ mode: WebSocketMode,
        request: Request,
        on client: Int32,
        initialBuffer: Data
    ) {
        guard let key = request.headers["sec-websocket-key"], !key.isEmpty else {
            _ = sendAll(client, Data("HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let accept = Data(digest).base64EncodedString()

        var upgrade = "HTTP/1.1 101 Switching Protocols\r\n"
            + "Upgrade: websocket\r\n"
            + "Connection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(accept)\r\n"
        if let proto = request.headers["sec-websocket-protocol"]?.split(separator: ",").first {
            upgrade += "Sec-WebSocket-Protocol: \(proto.trimmingCharacters(in: .whitespaces))\r\n"
        }
        upgrade += "\r\n"
        guard sendAll(client, Data(upgrade.utf8)) else { return }

        var buffer = initialBuffer
        var scratch = [UInt8](repeating: 0, count: 16 * 1024)

        func pushBurst(count: Int, size: Int, binary: Bool) -> Bool {
            let payload: Data
            if binary {
                var bytes = Data(count: size)
                bytes.withUnsafeMutableBytes { raw in
                    guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                    for i in 0..<size { p[i] = UInt8(i & 0xFF) }
                }
                payload = bytes
            } else {
                payload = Data(String(repeating: "x", count: size).utf8)
            }
            let opcode: UInt8 = binary ? 0x82 : 0x81
            let frame = Self.encodeWSFrame(opcode: opcode, payload: payload)
            for _ in 0..<count {
                guard sendAll(client, frame) else { return false }
                incrementWSFramesSent()
            }
            let sentinel = Self.encodeWSFrame(opcode: 0x81, payload: Data("done".utf8))
            guard sendAll(client, sentinel) else { return false }
            incrementWSFramesSent()
            return true
        }

        switch mode {
        case .burst(let count, let size, let binary, let waitForTrigger):
            if !waitForTrigger {
                guard pushBurst(count: count, size: size, binary: binary) else { return }
            }
            // Remain open to handle trigger ("go"), ping, or clean close frame.
            while !isStopped() {
                guard let (opcode, payload) = readWSFrame(from: client, buffer: &buffer, scratch: &scratch) else {
                    return
                }
                incrementWSFramesReceived()
                switch opcode {
                case 0x08: // close
                    _ = sendAll(client, Self.encodeWSFrame(opcode: 0x88, payload: Data()))
                    return
                case 0x09: // ping -> pong
                    guard sendAll(client, Self.encodeWSFrame(opcode: 0x8A, payload: payload)) else { return }
                    incrementWSFramesSent()
                case 0x01: // text
                    if waitForTrigger, String(decoding: payload, as: UTF8.self) == "go" {
                        guard pushBurst(count: count, size: size, binary: binary) else { return }
                    }
                default:
                    break
                }
            }

        case .echo:
            while !isStopped() {
                guard let (opcode, payload) = readWSFrame(from: client, buffer: &buffer, scratch: &scratch) else {
                    return
                }
                incrementWSFramesReceived()
                switch opcode {
                case 0x08: // close
                    _ = sendAll(client, Self.encodeWSFrame(opcode: 0x88, payload: Data()))
                    return
                case 0x09: // ping -> pong
                    guard sendAll(client, Self.encodeWSFrame(opcode: 0x8A, payload: payload)) else { return }
                    incrementWSFramesSent()
                case 0x01, 0x02: // text or binary echo
                    guard sendAll(client, Self.encodeWSFrame(opcode: 0x80 | opcode, payload: payload)) else { return }
                    incrementWSFramesSent()
                default:
                    break
                }
            }
        }
    }

    private func readWSFrame(
        from client: Int32,
        buffer: inout Data,
        scratch: inout [UInt8]
    ) -> (opcode: UInt8, payload: Data)? {
        func ensure(_ count: Int) -> Bool {
            while buffer.count < count {
                let n = Darwin.recv(client, &scratch, scratch.count, 0)
                guard n > 0 else { return false }
                addBytesReceived(Int64(n))
                buffer.append(contentsOf: scratch.prefix(n))
            }
            return true
        }

        guard ensure(2) else { return nil }
        let b0 = buffer[buffer.startIndex]
        let b1 = buffer[buffer.index(after: buffer.startIndex)]
        let opcode = b0 & 0x0F
        let masked = (b1 & 0x80) != 0
        var length = UInt64(b1 & 0x7F)
        var offset = 2

        if length == 126 {
            guard ensure(4) else { return nil }
            length = (UInt64(buffer[buffer.startIndex + 2]) << 8) | UInt64(buffer[buffer.startIndex + 3])
            offset = 4
        } else if length == 127 {
            guard ensure(10) else { return nil }
            length = 0
            for i in 0..<8 {
                length = (length << 8) | UInt64(buffer[buffer.startIndex + 2 + i])
            }
            offset = 10
        }

        guard length <= 16 * 1024 * 1024 else { return nil }
        let maskLen = masked ? 4 : 0
        let totalNeeded = offset + maskLen + Int(length)
        guard ensure(totalNeeded) else { return nil }

        var payload = Data(count: Int(length))
        if masked {
            let maskStart = buffer.startIndex + offset
            let m0 = buffer[maskStart]
            let m1 = buffer[maskStart + 1]
            let m2 = buffer[maskStart + 2]
            let m3 = buffer[maskStart + 3]
            let mask = (m0, m1, m2, m3)
            let dataStart = maskStart + 4
            let len = Int(length)
            payload.withUnsafeMutableBytes { dstRaw in
                buffer.withUnsafeBytes { srcRaw in
                    guard let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress,
                          let src = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                    let s = src.advanced(by: dataStart - buffer.startIndex)
                    for i in 0..<len {
                        let k: UInt8
                        switch i & 3 {
                        case 0: k = mask.0
                        case 1: k = mask.1
                        case 2: k = mask.2
                        default: k = mask.3
                        }
                        dst[i] = s[i] ^ k
                    }
                }
            }
        } else if length > 0 {
            let start = buffer.startIndex + offset
            payload = buffer.subdata(in: start..<(start + Int(length)))
        }

        buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + totalNeeded))
        return (opcode, payload)
    }

    private static func encodeWSFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        let len = payload.count
        frame.reserveCapacity(10 + len)
        frame.append(opcode)
        if len < 126 {
            frame.append(UInt8(len))
        } else if len <= Int(UInt16.max) {
            frame.append(126)
            frame.append(UInt8((len >> 8) & 0xFF))
            frame.append(UInt8(len & 0xFF))
        } else {
            frame.append(127)
            let u64 = UInt64(len)
            for shift in stride(from: 56, through: 0, by: -8) {
                frame.append(UInt8((u64 >> shift) & 0xFF))
            }
        }
        frame.append(payload)
        return frame
    }

    // MARK: - Low-Level Send & Counter Helpers

    private func sendAll(_ client: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            return sendRaw(client, base: base, count: raw.count)
        }
    }

    private func sendZeroCopy(
        _ client: Int32,
        data: Data,
        range: Range<Int>,
        chunkSize: Int,
        chunkDelayUs: UInt32
    ) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = range.lowerBound
            let limit = range.upperBound
            while offset < limit {
                if isStopped() { return false }
                let len = min(chunkSize, limit - offset)
                guard sendRaw(client, base: base.advanced(by: offset), count: len) else {
                    return false
                }
                offset += len
                if chunkDelayUs > 0 && offset < limit {
                    usleep(chunkDelayUs)
                }
            }
            return true
        }
    }

    private func sendRaw(_ client: Int32, base: UnsafeRawPointer, count: Int) -> Bool {
        var sent = 0
        while sent < count {
            let n = Darwin.send(client, base.advanced(by: sent), count - sent, 0)
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { return false }
            sent += n
        }
        addBytesSent(Int64(sent))
        return true
    }

    private func addBytesSent(_ count: Int64) {
        lock.lock()
        counters.bytesSent += count
        lock.unlock()
    }

    private func addBytesReceived(_ count: Int64) {
        lock.lock()
        counters.bytesReceived += count
        lock.unlock()
    }

    private func incrementWSFramesSent() {
        lock.lock()
        counters.wsFramesSent += 1
        lock.unlock()
    }

    private func incrementWSFramesReceived() {
        lock.lock()
        counters.wsFramesReceived += 1
        lock.unlock()
    }

    private static func sleepMs(_ ms: Double) {
        guard ms > 0 else { return }
        usleep(useconds_t(ms * 1000.0))
    }

    private static func posixError(_ operation: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [NSLocalizedDescriptionKey: "\(operation) failed: \(String(cString: strerror(errno)))"]
        )
    }

    // MARK: - Deterministic Synthetic Payloads

    /// Valid minimal 1×1 PNG (67 bytes), accepted by `NSImage(data:)`.
    static let minimalPNG: Data = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
    )!

    /// Deterministic binary buffer of `size` bytes (non-zero repeating pattern).
    static func deterministicBytes(_ size: Int) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { raw in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<size {
                p[i] = UInt8((i &* 31 &+ 17) & 0xFF)
            }
        }
        return data
    }

    /// Deterministic RSS 2.0 XML feed padded to ~`approxBytes`.
    static func syntheticRSSFeed(id: Int, itemCount: Int = 25, approxBytes: Int = 64 * 1024) -> Data {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel>
        <title>Bench Feed \(id)</title>
        <link>http://127.0.0.1/feed-\(id)</link>
        <description>Deterministic benchmark RSS feed \(id)</description>
        """
        let perItemPad = max(64, (approxBytes - xml.utf8.count) / max(1, itemCount) - 180)
        let pad = String(repeating: "benchmark-rss-entry-payload ", count: max(1, perItemPad / 28))
        for i in 0..<itemCount {
            xml += """
            <item>
              <title>Feed \(id) Post \(i)</title>
              <link>https://bench-\(id).example/posts/\(i)</link>
              <guid>https://bench-\(id).example/posts/\(i)</guid>
              <pubDate>Mon, 01 Dec 2025 12:00:00 GMT</pubDate>
              <description><![CDATA[\(pad) item \(i)]]></description>
            </item>
            """
        }
        xml += "</channel></rss>\n"
        return Data(xml.utf8)
    }

    /// Deterministic EasyList-style adblock rules list (~`ruleCount` rules).
    static func syntheticFilterList(id: Int, ruleCount: Int = 1200) -> Data {
        var lines: [String] = []
        lines.reserveCapacity(ruleCount + 2)
        lines.append("! Title: Bench Filter List \(id)")
        lines.append("! Version: 20261206")
        for i in 0..<ruleCount {
            lines.append("||ads-\(id)-\(i).bench.invalid/tracker-\(i).js^")
        }
        return Data(lines.joined(separator: "\n").utf8)
    }
}
