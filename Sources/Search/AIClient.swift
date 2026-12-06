import Foundation
import OSLog

// The AI add-on's requests, and nothing else's: a session of its own, with
// no cookies, no cache and nothing remembered, that speaks only to the
// provider chosen — https, or plain http to this Mac alone — and follows no
// redirect, so a key never goes anywhere but the host it was kept for.
// Search lets pages load from anywhere (NSAllowsArbitraryLoads, as a browser
// must), so none of this is left to App Transport Security.
//
// Three ways of writing a request cover every provider: OpenAI's chat
// completions (OpenAI, OpenRouter, Ollama, LM Studio), Anthropic's messages
// and Gemini's generateContent. Each answer comes back a piece at a time, as
// server-sent events, and is handed on as text.
//
// Nothing of a request is logged: not the page, the question, the answer,
// the address with its query or a header. An error says what the provider
// said, with any key it echoed taken out.

struct AIMessage: Equatable {
    enum Role: String { case user, assistant }
    let role: Role
    let text: String
}

enum AIError: LocalizedError, Equatable {
    case noKey
    case refusedHost
    case http(Int, String)
    case unreadable
    case unreachable(String)

    var errorDescription: String? {
        switch self {
        case .noKey: return "No key is kept for this provider."
        case .refusedHost: return "That address isn't the provider's."
        case .http(let status, let said): return said.isEmpty ? "The provider answered \(status)." : "\(said) (\(status))"
        case .unreadable: return "The provider's answer couldn't be read."
        case .unreachable(let why): return why
        }
    }
}

final class AIClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = AIClient()

    private static let log = Logger(subsystem: "com.officecommun.search", category: "AI")
    private let delegateQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "com.officecommun.search.ai.sse"
        q.maxConcurrentOperationCount = 1
        q.qualityOfService = .userInitiated
        return q
    }()
    private let flushQueue = DispatchQueue(label: "com.officecommun.search.ai.flush", qos: .userInitiated)
    private let streamsLock = NSLock()
    private var streams: [Int: StreamState] = [:]

    private var session: URLSession {
        ProxyNetwork.kept("ai") {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.urlCredentialStorage = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 300
            ProxyNetwork.stamp(configuration)
            return URLSession(configuration: configuration, delegate: self, delegateQueue: delegateQueue)
        }
    }

    /// Where a provider's requests may go: its own host, over https, or
    /// this Mac over plain http for the apps that run on it.
    static func allowed(_ url: URL, for provider: AIProvider) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased(),
              url.user == nil, url.password == nil
        else { return false }
        let loopback = host == "127.0.0.1" || host == "::1" || host == "localhost"
        if provider.isLocal || (Store.testing && AIProvider.mock != nil) {
            return (scheme == "http" || scheme == "https") && loopback && host == provider.host
        }
        return scheme == "https" && host == provider.host
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let state = streamState(for: dataTask.taskIdentifier) else {
            completionHandler(.allow)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            finishStream(id: dataTask.taskIdentifier, state: state, error: AIError.unreadable)
            completionHandler(.cancel)
            return
        }
        state.setStatusCode(http.statusCode)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let state = streamState(for: dataTask.taskIdentifier) else { return }
        if state.handleData(data) {
            removeStreamState(for: dataTask.taskIdentifier)
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = removeStreamState(for: task.taskIdentifier) else { return }
        state.handleComplete(error: error)
    }

    private func streamState(for id: Int) -> StreamState? {
        streamsLock.lock()
        defer { streamsLock.unlock() }
        return streams[id]
    }

    @discardableResult
    private func removeStreamState(for id: Int) -> StreamState? {
        streamsLock.lock()
        defer { streamsLock.unlock() }
        return streams.removeValue(forKey: id)
    }

    private func finishStream(id: Int, state: StreamState, error: Error?) {
        removeStreamState(for: id)
        state.terminate(error: error)
    }

    struct SSEParser: Sendable {
        private struct OpenAIChunk: Decodable {
            struct Choice: Decodable {
                struct Delta: Decodable { let content: String? }
                let delta: Delta?
            }
            let choices: [Choice]?
        }

        private struct AnthropicChunk: Decodable {
            struct Delta: Decodable {
                let type: String?
                let text: String?
            }
            let type: String?
            let delta: Delta?
        }

        private struct GeminiChunk: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable {
                        let text: String?
                        let thought: Bool?
                    }
                    let parts: [Part]?
                }
                let content: Content?
            }
            let candidates: [Candidate]?
        }

        let wire: AIProvider.Wire
        let key: String?
        private let decoder = JSONDecoder()
        private var buffer = Data()
        private var cursor = 0
        private var event = ""
        private(set) var finished = false

        init(wire: AIProvider.Wire, key: String?) {
            self.wire = wire
            self.key = key
        }

        mutating func feed(_ chunk: Data, emit: (String) -> Void) throws {
            guard !finished, !chunk.isEmpty else { return }
            buffer.append(chunk)
            let count = buffer.count
            while cursor < count {
                let nl: Int? = buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                    for i in cursor..<count where base[i] == 0x0A {
                        return i
                    }
                    return nil
                }
                guard let nl else { break }
                let lineStart = cursor
                cursor = nl + 1
                try processLine(from: lineStart, to: nl, emit: emit)
                if finished { break }
            }
            if cursor == buffer.count {
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            } else if cursor >= 4096 {
                buffer.removeSubrange(0..<cursor)
                cursor = 0
            }
        }

        mutating func finish(emit: (String) -> Void) throws {
            if !finished, cursor < buffer.count {
                try processLine(from: cursor, to: buffer.count, emit: emit)
            }
            buffer.removeAll(keepingCapacity: false)
            cursor = 0
            finished = true
        }

        private mutating func processLine(from rawStart: Int, to rawEnd: Int, emit: (String) -> Void) throws {
            var start = rawStart
            var end = rawEnd
            if end > start, buffer[end - 1] == 0x0D {
                end -= 1
            }
            if start == end {
                event = ""
                return
            }
            let length = end - start
            if length >= 6,
               buffer[start] == 0x65, buffer[start + 1] == 0x76, buffer[start + 2] == 0x65,
               buffer[start + 3] == 0x6E, buffer[start + 4] == 0x74, buffer[start + 5] == 0x3A {
                start += 6
                while start < end, buffer[start] == 0x20 || buffer[start] == 0x09 { start += 1 }
                while end > start, buffer[end - 1] == 0x20 || buffer[end - 1] == 0x09 { end -= 1 }
                event = String(decoding: buffer[start..<end], as: UTF8.self)
                return
            }
            guard length >= 5,
                  buffer[start] == 0x64, buffer[start + 1] == 0x61, buffer[start + 2] == 0x74,
                  buffer[start + 3] == 0x61, buffer[start + 4] == 0x3A
            else { return }
            start += 5
            while start < end, buffer[start] == 0x20 || buffer[start] == 0x09 { start += 1 }
            while end > start, buffer[end - 1] == 0x20 || buffer[end - 1] == 0x09 { end -= 1 }
            let payloadLength = end - start
            guard payloadLength > 0 else { return }
            if payloadLength == 6,
               buffer[start] == 0x5B, buffer[start + 1] == 0x44, buffer[start + 2] == 0x4F,
               buffer[start + 3] == 0x4E, buffer[start + 4] == 0x45, buffer[start + 5] == 0x5D {
                finished = true
                return
            }
            let maybeError: Bool = event == "error" || buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                let needle: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (0x22, 0x65, 0x72, 0x72, 0x6F, 0x72, 0x22)
                if payloadLength < 7 { return false }
                let last = end - 7
                var i = start
                while i <= last {
                    if base[i] == needle.0, base[i + 1] == needle.1, base[i + 2] == needle.2,
                       base[i + 3] == needle.3, base[i + 4] == needle.4, base[i + 5] == needle.5,
                       base[i + 6] == needle.6 {
                        return true
                    }
                    i += 1
                }
                return false
            }
            if maybeError {
                let json: [String: Any]? = buffer.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return nil }
                    let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: start)),
                                     count: payloadLength, deallocator: .none)
                    return try? JSONSerialization.jsonObject(with: slice) as? [String: Any]
                }
                if let json {
                    if let failure = AIClient.failure(json, event: event, hiding: key) {
                        throw failure
                    }
                    if let piece = AIClient.piece(wire, json), !piece.isEmpty {
                        emit(piece)
                    }
                }
                return
            }
            let decodedPiece: String? = buffer.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return nil }
                let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: start)),
                                 count: payloadLength, deallocator: .none)
                switch wire {
                case .openAI:
                    return (try? decoder.decode(OpenAIChunk.self, from: slice))?.choices?.first?.delta?.content
                case .anthropic:
                    guard let chunk = try? decoder.decode(AnthropicChunk.self, from: slice),
                          chunk.type == "content_block_delta",
                          chunk.delta?.type == "text_delta"
                    else { return nil }
                    return chunk.delta?.text
                case .gemini:
                    guard let parts = (try? decoder.decode(GeminiChunk.self, from: slice))?.candidates?.first?.content?.parts else { return nil }
                    var piece = ""
                    for part in parts where part.thought != true {
                        if let text = part.text { piece += text }
                    }
                    return piece
                }
            }
            if let decodedPiece, !decodedPiece.isEmpty {
                emit(decodedPiece)
            }
        }
    }

    private final class StreamState: @unchecked Sendable {
        private enum Completion {
            case none
            case finish
            case fail(Error)
        }

        private let lock = NSLock()
        private let provider: AIProvider
        private let key: String?
        private let continuation: AsyncThrowingStream<String, Error>.Continuation
        private let flushQueue: DispatchQueue
        private let coalesceInterval: TimeInterval
        private var parser: SSEParser
        private var statusCode = 0
        private var errorBody = Data()
        private var pending = ""
        private var sentFirst = false
        private var flushWork: DispatchWorkItem?
        private var done = false

        init(provider: AIProvider, key: String?, continuation: AsyncThrowingStream<String, Error>.Continuation,
             flushQueue: DispatchQueue, coalesceInterval: TimeInterval = 0.016) {
            self.provider = provider
            self.key = key
            self.continuation = continuation
            self.flushQueue = flushQueue
            self.coalesceInterval = coalesceInterval
            self.parser = SSEParser(wire: provider.wire, key: key)
        }

        func setStatusCode(_ code: Int) {
            lock.lock()
            statusCode = code
            lock.unlock()
        }

        private func deliver(yields: [String], completion: Completion) {
            for piece in yields where !piece.isEmpty {
                continuation.yield(piece)
            }
            switch completion {
            case .none:
                break
            case .finish:
                continuation.finish()
            case .fail(let error):
                continuation.finish(throwing: error)
            }
        }

        func handleData(_ data: Data) -> Bool {
            var yields: [String] = []
            var completion: Completion = .none
            var shouldCancel = false
            lock.lock()
            if done {
                lock.unlock()
                return true
            }
            if !(200..<300).contains(statusCode) {
                let remaining = 4096 - errorBody.count
                if remaining > 0 {
                    errorBody.append(data.prefix(remaining))
                }
                if errorBody.count >= 4096 {
                    let message = AIClient.said(errorBody, hiding: key)
                    completion = markFinishedLocked(error: AIError.http(statusCode, message), yields: &yields)
                    shouldCancel = true
                }
            } else {
                do {
                    try parser.feed(data) { piece in
                        enqueuePieceLocked(piece, yields: &yields)
                    }
                    if parser.finished {
                        completion = markFinishedLocked(error: nil, yields: &yields)
                        shouldCancel = true
                    }
                } catch let error as AIError {
                    completion = markFinishedLocked(error: error, yields: &yields)
                    shouldCancel = true
                } catch {
                    completion = markFinishedLocked(error: AIError.unreadable, yields: &yields)
                    shouldCancel = true
                }
            }
            lock.unlock()
            deliver(yields: yields, completion: completion)
            return shouldCancel
        }

        func handleComplete(error: Error?) {
            var yields: [String] = []
            var completion: Completion = .none
            lock.lock()
            if done {
                lock.unlock()
                return
            }
            if let error {
                if let urlError = error as? URLError {
                    if urlError.code == .cancelled {
                        completion = markFinishedLocked(error: nil, yields: &yields)
                    } else {
                        completion = markFinishedLocked(error: AIError.unreachable(AIClient.reason(urlError, provider)), yields: &yields)
                    }
                } else {
                    completion = markFinishedLocked(error: AIError.unreadable, yields: &yields)
                }
            } else if statusCode == 0 {
                completion = markFinishedLocked(error: AIError.unreadable, yields: &yields)
            } else if !(200..<300).contains(statusCode) {
                let message = AIClient.said(errorBody, hiding: key)
                completion = markFinishedLocked(error: AIError.http(statusCode, message), yields: &yields)
            } else {
                do {
                    try parser.finish { piece in
                        enqueuePieceLocked(piece, yields: &yields)
                    }
                    completion = markFinishedLocked(error: nil, yields: &yields)
                } catch let error as AIError {
                    completion = markFinishedLocked(error: error, yields: &yields)
                } catch {
                    completion = markFinishedLocked(error: AIError.unreadable, yields: &yields)
                }
            }
            lock.unlock()
            deliver(yields: yields, completion: completion)
        }

        func terminate(error: Error?) {
            var yields: [String] = []
            var completion: Completion = .none
            lock.lock()
            if !done {
                completion = markFinishedLocked(error: error, yields: &yields)
            }
            lock.unlock()
            deliver(yields: yields, completion: completion)
        }

        private func enqueuePieceLocked(_ piece: String, yields: inout [String]) {
            if !sentFirst {
                sentFirst = true
                yields.append(piece)
                return
            }
            pending += piece
            if pending.utf8.count >= 512 {
                drainPendingLocked(into: &yields)
            } else if flushWork == nil {
                let work = DispatchWorkItem { [weak self] in
                    self?.flushFromTimer()
                }
                flushWork = work
                flushQueue.asyncAfter(deadline: .now() + coalesceInterval, execute: work)
            }
        }

        private func flushFromTimer() {
            var yields: [String] = []
            lock.lock()
            flushWork = nil
            if !done {
                drainPendingLocked(into: &yields)
            }
            lock.unlock()
            deliver(yields: yields, completion: .none)
        }

        private func drainPendingLocked(into yields: inout [String]) {
            flushWork?.cancel()
            flushWork = nil
            guard !pending.isEmpty else { return }
            yields.append(pending)
            pending.removeAll(keepingCapacity: true)
        }

        private func markFinishedLocked(error: Error?, yields: inout [String]) -> Completion {
            guard !done else { return .none }
            drainPendingLocked(into: &yields)
            done = true
            return error.map { .fail($0) } ?? .finish
        }
    }

    // MARK: - asking

    func stream(_ provider: AIProvider, model: String, system: String, messages: [AIMessage],
                key: String?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let request: URLRequest
            do {
                request = try Self.request(provider, model: model, system: system, messages: messages, key: key)
            } catch let error as AIError {
                continuation.finish(throwing: error)
                return
            } catch {
                continuation.finish(throwing: AIError.unreadable)
                return
            }
            let dataTask = session.dataTask(with: request)
            let id = dataTask.taskIdentifier
            let state = StreamState(provider: provider, key: key, continuation: continuation, flushQueue: flushQueue)
            streamsLock.lock()
            streams[id] = state
            streamsLock.unlock()
            continuation.onTermination = { [weak self] _ in
                if let removed = self?.removeStreamState(for: id) {
                    removed.terminate(error: nil)
                }
                dataTask.cancel()
            }
            dataTask.resume()
        }
    }

    /// The request as the provider wants it, with the key in a header — never
    /// in the address, which ends up in errors and logs — and only once the
    /// address is known to be the provider's own.
    static func request(_ provider: AIProvider, model: String, system: String, messages: [AIMessage],
                        key: String?) throws -> URLRequest {
        let url: URL
        var body: [String: Any]
        switch provider.wire {
        case .openAI:
            url = provider.base.appendingPathComponent("chat/completions")
            body = [
                "model": model, "stream": true,
                "messages": [["role": "system", "content": system]] + messages.map { ["role": $0.role.rawValue, "content": $0.text] },
            ]
            // Only providers that keep nothing of the request.
            if provider == .openRouter { body["provider"] = ["zdr": true] }
            // A limit on the answer, for every one: OpenAI's own models take
            // it under its newer name.
            body[provider == .openAI ? "max_completion_tokens" : "max_tokens"] = 2048
        case .anthropic:
            url = provider.base.appendingPathComponent("messages")
            body = [
                "model": model, "stream": true, "max_tokens": 2048, "system": system,
                "messages": messages.map { ["role": $0.role.rawValue, "content": $0.text] },
            ]
        case .gemini:
            // The model's name is part of the path; nothing of the key is.
            let name = model.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._"))) ?? ""
            var parts = URLComponents(url: provider.base.appendingPathComponent("models/\(name):streamGenerateContent"), resolvingAgainstBaseURL: false)
            parts?.queryItems = [URLQueryItem(name: "alt", value: "sse")]
            guard let made = parts?.url else { throw AIError.refusedHost }
            url = made
            body = [
                "systemInstruction": ["parts": [["text": system]]],
                "contents": messages.map { ["role": $0.role == .user ? "user" : "model", "parts": [["text": $0.text]]] },
                "generationConfig": ["maxOutputTokens": 2048],
            ]
        }
        guard allowed(url, for: provider) else { throw AIError.refusedHost }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if !provider.isLocal {
            guard let key, !key.isEmpty else { throw AIError.noKey }
            switch provider.wire {
            case .anthropic:
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            case .gemini:
                request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            case .openAI:
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// OpenRouter's one-time code, and the flow's verifier, for a key of
    /// the account's own (see AISignIn).
    func exchange(code: String, verifier: String) async throws -> String {
        let url = AIProvider.openRouter.base.appendingPathComponent("auth/keys")
        guard Self.allowed(url, for: .openRouter) else { throw AIError.refusedHost }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["code": code, "code_verifier": verifier, "code_challenge_method": "S256"])
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request, delegate: self)
        } catch let error as URLError {
            throw AIError.unreachable(Self.reason(error, .openRouter))
        }
        guard let http = response as? HTTPURLResponse else { throw AIError.unreadable }
        guard (200..<300).contains(http.statusCode) else { throw AIError.http(http.statusCode, Self.said(data, hiding: nil)) }
        guard let key = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["key"] as? String,
              !key.isEmpty, key.count < 400
        else { throw AIError.unreadable }
        return key
    }

    /// The models an app on this Mac has, asked only when Settings shows
    /// them. Ollama's "cloud" models, which it runs on ollama.com, are left
    /// out: nothing chosen here leaves this Mac.
    func localModels(_ provider: AIProvider) async -> [String] {
        guard provider.isLocal else { return [] }
        let url = provider == .ollama
            ? provider.base.deletingLastPathComponent().appendingPathComponent("api/tags")
            : provider.base.appendingPathComponent("models")
        guard Self.allowed(url, for: provider) else { return [] }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2
        guard let (data, response) = try? await session.data(for: request, delegate: self),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        if provider == .ollama {
            return (json["models"] as? [[String: Any]] ?? []).compactMap { model in
                guard let name = model["name"] as? String, model["remote_host"] == nil, model["remote_model"] == nil,
                      !name.hasSuffix("-cloud"), !name.contains(":cloud"), !name.contains("-cloud:")
                else { return nil }
                return name
            }
        }
        return (json["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
    }

    // MARK: - reading

    /// The text in one event, for each way of writing.
    static func piece(_ wire: AIProvider.Wire, _ json: [String: Any]) -> String? {
        switch wire {
        case .openAI:
            let choice = (json["choices"] as? [[String: Any]])?.first
            return (choice?["delta"] as? [String: Any])?["content"] as? String
        case .anthropic:
            guard json["type"] as? String == "content_block_delta",
                  let delta = json["delta"] as? [String: Any], delta["type"] as? String == "text_delta"
            else { return nil }
            return delta["text"] as? String
        case .gemini:
            let candidate = (json["candidates"] as? [[String: Any]])?.first
            let parts = (candidate?["content"] as? [String: Any])?["parts"] as? [[String: Any]] ?? []
            // A model that thinks marks those parts; only the answer is shown.
            return parts.filter { $0["thought"] as? Bool != true }.compactMap { $0["text"] as? String }.joined()
        }
    }

    /// An error sent inside the stream, as Anthropic and OpenRouter do.
    static func failure(_ json: [String: Any], event: String, hiding key: String?) -> AIError? {
        guard event == "error" || json["type"] as? String == "error" || json["error"] != nil else { return nil }
        let error = json["error"] as? [String: Any]
        let said = (error?["message"] as? String) ?? (json["error"] as? String) ?? ""
        return .http((error?["code"] as? Int) ?? 500, scrub(String(said.prefix(300)), hiding: key))
    }

    /// What an error's body says, in a line, with any key taken out: some
    /// providers quote part of a refused key back.
    static func said(_ body: Data, hiding key: String?) -> String {
        let json = try? JSONSerialization.jsonObject(with: body)
        var message = ""
        if let object = json as? [String: Any] {
            let error = object["error"]
            message = (error as? [String: Any])?["message"] as? String ?? (error as? String) ?? (object["message"] as? String) ?? ""
        } else if let list = json as? [[String: Any]], let first = list.first?["error"] as? [String: Any] {
            message = first["message"] as? String ?? ""
        }
        return scrub(String(message.prefix(300)), hiding: key)
    }

    private static let scrubShapes: [NSRegularExpression] = [
        try! NSRegularExpression(pattern: #"sk-[A-Za-z0-9_\-*.]{6,}"#),
        try! NSRegularExpression(pattern: #"AIza[A-Za-z0-9_\-]{10,}"#),
        try! NSRegularExpression(pattern: #"AQ\.[A-Za-z0-9_\-]{10,}"#),
        try! NSRegularExpression(pattern: #"gsk_[A-Za-z0-9]{10,}"#),
    ]

    static func scrub(_ text: String, hiding key: String?) -> String {
        var text = text
        if let key, key.count >= 8 {
            text = text.replacingOccurrences(of: key, with: "••••")
            text = text.replacingOccurrences(of: String(key.prefix(8)), with: "••••")
            text = text.replacingOccurrences(of: String(key.suffix(4)), with: "••••")
        }
        for shape in scrubShapes {
            let range = NSRange(text.startIndex..., in: text)
            text = shape.stringByReplacingMatches(in: text, range: range, withTemplate: "••••")
        }
        return text
    }

    private static func reason(_ error: URLError, _ provider: AIProvider) -> String {
        switch error.code {
        case .cannotConnectToHost where provider.isLocal: return "\(provider.name) isn't running on this Mac."
        case .notConnectedToInternet: return "This Mac is offline."
        case .timedOut: return "\(provider.name) took too long to answer."
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .secureConnectionFailed:
            return "The connection to \(provider.name) isn't secure."
        default: return "\(provider.name) couldn't be reached."
        }
    }
}
