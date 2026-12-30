import Foundation
import WebKit

@available(macOS 15.4, *)
@MainActor
enum ExtensionSocket {
    static let name = ExtensionShims.application + ".socket"

    private nonisolated static let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "search.extension-socket.delegate"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private final class SessionRouter: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var active: [ObjectIdentifier: Connection] = [:]

        nonisolated func register(_ connection: Connection, for task: URLSessionWebSocketTask) {
            lock.lock()
            active[ObjectIdentifier(task)] = connection
            lock.unlock()
        }

        nonisolated func unregister(_ task: URLSessionWebSocketTask) {
            lock.lock()
            active.removeValue(forKey: ObjectIdentifier(task))
            lock.unlock()
        }

        nonisolated private func connection(for task: URLSessionTask) -> Connection? {
            lock.lock()
            defer { lock.unlock() }
            return active[ObjectIdentifier(task)]
        }

        nonisolated private func takeConnection(for task: URLSessionTask) -> Connection? {
            lock.lock()
            defer { lock.unlock() }
            return active.removeValue(forKey: ObjectIdentifier(task))
        }

        nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol chosen: String?) {
            guard let connection = connection(for: webSocketTask) else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    connection.handleOpen(chosen: chosen, task: webSocketTask)
                }
            }
        }

        nonisolated func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
            guard let connection = connection(for: webSocketTask) else { return }
            let reasonText = reason.map { String(decoding: $0, as: UTF8.self) } ?? ""
            connection.pump.enqueueClose(CloseEvent(code: closeCode.rawValue, reason: reasonText, clean: true, failed: false))
        }

        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let connection = takeConnection(for: task) else { return }
            if error != nil {
                connection.pump.enqueueClose(CloseEvent(code: 1006, reason: "", clean: false, failed: true))
            } else {
                connection.pump.enqueueClose(CloseEvent(code: 1005, reason: "", clean: true, failed: false))
            }
        }
    }

    private nonisolated static let router = SessionRouter()

    private static func session(for profile: UUID) -> URLSession {
        ProxyNetwork.kept("extension-socket", for: profile) {
            let configuration = Self.configuration
            ProxyNetwork.stamp(configuration, for: profile)
            return URLSession(configuration: configuration, delegate: router, delegateQueue: delegateQueue)
        }
    }

    /// Nothing kept between sockets: no cookies, no cache, no saved
    /// sign-ins. One session serves every extension of a profile.
    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        return configuration
    }

    private static var open: [ObjectIdentifier: Connection] = [:]

    static func connect(_ port: WKWebExtension.MessagePort, from extensionID: String, profile: UUID) {
        let connection = Connection(port: port, origin: "\(Extensions.scheme)://\(extensionID)", profile: profile)
        let key = ObjectIdentifier(connection)
        open[key] = connection
        connection.onEnd = { open[key] = nil }
    }

    fileprivate struct CloseEvent: Sendable {
        let code: Int
        let reason: String
        let clean: Bool
        let failed: Bool
    }

    fileprivate final class ReceivePump: @unchecked Sendable {
        private static let maxBatchFrames = 64
        private static let maxBatchBytes = 256 * 1024
        private static let highWaterBytes = 4 * 1024 * 1024
        private static let lowWaterBytes = 1 * 1024 * 1024

        private let lock = NSLock()
        private var pendingFrames: [(frame: [String], bytes: Int)] = []
        private var pendingBytes = 0
        private var inFlight = false
        private var closed = false
        private var pendingClose: CloseEvent?
        private var pauseContinuation: CheckedContinuation<Void, Never>?
        private var receiveTask: Task<Void, Never>?
        private weak var connection: Connection?

        nonisolated init(connection: Connection) {
            self.connection = connection
        }

        nonisolated func start(task: URLSessionWebSocketTask) {
            let pump = self
            let loop = Task.detached(priority: .userInitiated) {
                while !Task.isCancelled {
                    guard let message = try? await task.receive() else { break }
                    let encoded: ([String], Int)
                    switch message {
                    case .string(let text):
                        encoded = (["t", text], text.utf8.count)
                    case .data(let data):
                        encoded = (["b", data.base64EncodedString()], data.count)
                    @unknown default:
                        continue
                    }
                    let shouldPause = pump.enqueue(frame: encoded.0, bytes: encoded.1)
                    if shouldPause == nil { break }
                    if shouldPause == true {
                        await pump.waitForDrain()
                    }
                }
            }
            lock.lock()
            if closed {
                lock.unlock()
                loop.cancel()
                return
            }
            receiveTask = loop
            lock.unlock()
        }

        nonisolated private func enqueue(frame: [String], bytes: Int) -> Bool? {
            var batchToSend: [[String]]?
            var shouldPause = false
            lock.lock()
            if closed {
                lock.unlock()
                return nil
            }
            pendingFrames.append((frame, bytes))
            pendingBytes += bytes
            if !inFlight {
                inFlight = true
                batchToSend = popBatchLocked()
            }
            shouldPause = pendingBytes >= Self.highWaterBytes
            lock.unlock()

            if let batchToSend {
                dispatchBatch(batchToSend)
            }
            return shouldPause
        }

        nonisolated private func waitForDrain() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if closed || pendingBytes <= Self.lowWaterBytes {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                let previous = pauseContinuation
                pauseContinuation = continuation
                lock.unlock()
                previous?.resume()
            }
        }

        nonisolated private func popBatchLocked() -> [[String]] {
            var batch: [[String]] = []
            var totalBytes = 0
            var count = 0
            while count < pendingFrames.count && count < Self.maxBatchFrames {
                let next = pendingFrames[count]
                if count > 0 && totalBytes + next.bytes > Self.maxBatchBytes { break }
                batch.append(next.frame)
                totalBytes += next.bytes
                count += 1
            }
            if count > 0 {
                pendingFrames.removeFirst(count)
                pendingBytes = max(0, pendingBytes - totalBytes)
            }
            return batch
        }

        nonisolated func onBatchSent() {
            var batchToSend: [[String]]?
            var closeToDeliver: CloseEvent?
            var toResume: CheckedContinuation<Void, Never>?

            lock.lock()
            if closed {
                toResume = pauseContinuation
                pauseContinuation = nil
                lock.unlock()
                toResume?.resume()
                return
            }
            if pendingBytes <= Self.lowWaterBytes {
                toResume = pauseContinuation
                pauseContinuation = nil
            }
            if !pendingFrames.isEmpty {
                batchToSend = popBatchLocked()
            } else {
                inFlight = false
                if let event = pendingClose {
                    pendingClose = nil
                    closed = true
                    if toResume == nil {
                        toResume = pauseContinuation
                        pauseContinuation = nil
                    }
                    closeToDeliver = event
                }
            }
            lock.unlock()

            toResume?.resume()
            if let batchToSend {
                dispatchBatch(batchToSend)
            } else if let closeToDeliver {
                dispatchClose(closeToDeliver)
            }
        }

        nonisolated func enqueueClose(_ event: CloseEvent) {
            var closeToDeliver: CloseEvent?
            var toResume: CheckedContinuation<Void, Never>?
            var taskToCancel: Task<Void, Never>?

            lock.lock()
            if closed {
                lock.unlock()
                return
            }
            if !inFlight && pendingFrames.isEmpty {
                closed = true
                toResume = pauseContinuation
                pauseContinuation = nil
                taskToCancel = receiveTask
                receiveTask = nil
                closeToDeliver = event
            } else if pendingClose == nil {
                pendingClose = event
            }
            lock.unlock()

            taskToCancel?.cancel()
            toResume?.resume()
            if let closeToDeliver {
                dispatchClose(closeToDeliver)
            }
        }

        nonisolated func stop() {
            lock.lock()
            closed = true
            pendingFrames.removeAll()
            pendingBytes = 0
            pendingClose = nil
            let toResume = pauseContinuation
            pauseContinuation = nil
            let taskToCancel = receiveTask
            receiveTask = nil
            lock.unlock()

            taskToCancel?.cancel()
            toResume?.resume()
        }

        nonisolated private func dispatchBatch(_ batch: [[String]]) {
            guard let connection else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    connection.sendBatch(batch)
                }
            }
        }

        nonisolated private func dispatchClose(_ event: CloseEvent) {
            guard let connection else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    connection.deliverClose(event)
                }
            }
        }
    }

    @MainActor
    final class Connection: NSObject {
        private let port: WKWebExtension.MessagePort
        private let origin: String
        private let sendQueue = DispatchQueue(label: "search.extension-socket.send", qos: .userInitiated)
        private var task: URLSessionWebSocketTask?
        private var ended = false
        nonisolated(unsafe) fileprivate var pump: ReceivePump!
        var onEnd: (() -> Void)?

        private let profile: UUID

        init(port: WKWebExtension.MessagePort, origin: String, profile: UUID) {
            self.port = port
            self.origin = origin
            self.profile = profile
            super.init()
            self.pump = ReceivePump(connection: self)
            port.messageHandler = { [weak self] message, _ in
                MainActor.assumeIsolated { self?.take(message) }
            }
            port.disconnectHandler = { [weak self] _ in
                MainActor.assumeIsolated { self?.end(tellingPort: false) }
            }
            post(["ready": true])
        }

        private func take(_ message: Any?) {
            guard let message = message as? [String: Any] else { return }
            if let word = message["__searchNative"] {
                if (word as? String) == "here?" { post(["__searchNative": "here"]) }
                return
            }
            if let address = message["open"] as? String {
                post(["ready": true])
                guard task == nil, !ended else { return }
                start(address, protocols: message["protocols"] as? [String] ?? [], userAgent: message["userAgent"] as? String)
            } else if let batch = message["sendBatch"] as? [[String]], let task {
                sendQueue.async {
                    for entry in batch where entry.count >= 2 {
                        if entry[0] == "t" {
                            task.send(.string(entry[1])) { _ in }
                        } else if entry[0] == "b", let data = Data(base64Encoded: entry[1]) {
                            task.send(.data(data)) { _ in }
                        }
                    }
                }
            } else if let text = message["send"] as? String, let task {
                sendQueue.async {
                    task.send(.string(text)) { _ in }
                }
            } else if let encoded = message["sendBinary"] as? String, let task {
                sendQueue.async {
                    if let data = Data(base64Encoded: encoded) {
                        task.send(.data(data)) { _ in }
                    }
                }
            } else if message["close"] != nil {
                let code = (message["close"] as? Int).flatMap(URLSessionWebSocketTask.CloseCode.init(rawValue:)) ?? .normalClosure
                let reason = (message["reason"] as? String).map { Data($0.utf8) }
                guard let task else { return fail() }
                sendQueue.async {
                    task.cancel(with: code, reason: reason)
                }
            }
        }

        private func start(_ address: String, protocols: [String], userAgent: String?) {
            guard task == nil, let url = URL(string: address), ["ws", "wss"].contains(url.scheme?.lowercased()) else {
                fail()
                return
            }
            var request = URLRequest(url: url)
            request.setValue(origin, forHTTPHeaderField: "Origin")
            if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
            if !protocols.isEmpty {
                request.setValue(protocols.joined(separator: ", "), forHTTPHeaderField: "Sec-WebSocket-Protocol")
            }
            let task = ExtensionSocket.session(for: profile).webSocketTask(with: request)
            self.task = task
            ExtensionSocket.router.register(self, for: task)
            task.resume()
        }

        fileprivate func handleOpen(chosen: String?, task: URLSessionWebSocketTask) {
            guard !ended else { return }
            post(["opened": chosen ?? ""])
            pump.start(task: task)
        }

        fileprivate func sendBatch(_ batch: [[String]]) {
            guard !ended, !port.isDisconnected else {
                pump.stop()
                return
            }
            let pump = self.pump!
            port.sendMessage(["batch": batch]) { _ in
                ExtensionSocket.delegateQueue.addOperation {
                    pump.onBatchSent()
                }
            }
        }

        fileprivate func deliverClose(_ event: CloseEvent) {
            guard !ended else { return }
            if event.failed {
                fail()
            } else {
                post(["closed": event.code, "reason": event.reason, "clean": event.clean])
                end(tellingPort: true)
            }
        }

        private func post(_ message: [String: Any]) {
            guard !port.isDisconnected else { return }
            port.sendMessage(message, completionHandler: nil)
        }

        private func fail() {
            post(["failed": true])
            post(["closed": 1006, "reason": "", "clean": false])
            end(tellingPort: true)
        }

        private func end(tellingPort: Bool) {
            guard !ended else { return }
            ended = true
            pump.stop()
            if let task {
                ExtensionSocket.router.unregister(task)
                task.cancel(with: .goingAway, reason: nil)
            }
            task = nil
            if tellingPort, !port.isDisconnected { port.disconnect() }
            onEnd?()
        }
    }
}
