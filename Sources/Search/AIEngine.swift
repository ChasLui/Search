import CryptoKit
import Foundation

// "On this Mac": the model runs here, in a small program of its own (the
// engine, Engine/search-ai-engine.cpp), and nothing about the page leaves
// the Mac. Neither the engine nor the model is in Search — a browser of a
// few megabytes stays one — they are downloaded when you turn this on: the
// engine as the signed feed offers it (Updater), the model from the one
// address and the one file pinned below.
//
// Nothing downloaded is taken on trust:
//   - the engine's hash is the signed feed's, its signature Office Commun's
//     Developer ID for its own identifier, checked again before every start;
//     and it must be sandboxed with nothing added — no network, no files —
//     or it isn't started at all;
//   - the model's size and SHA-256 are pinned here, and checked on the very
//     file the engine gets: Search opens it, hashes what it opened, and hands
//     that open file over (descriptor 3), so another file can't be put in its
//     place. (Something already able to write to Search's folder could still
//     change the file itself afterwards; what it reaches then is the engine,
//     inside its sandbox.) The engine can read nothing else;
//   - the engine is started suspended, checked again as the process it now
//     is — its signature, identifier and entitlements, as the system loaded
//     them, so a file swapped after the first check is caught — and only
//     then let run, answerable for itself rather than as Search.
// It is started with nothing of Search's: no other descriptor, no
// environment. It is stopped after five idle minutes, giving its memory back.

@MainActor
final class AIEngine: ObservableObject {
    static let shared = AIEngine()

    /// The model: Qwen3 1.7B, as the bake-off chose it (27 Sep 2026).
    struct Pin {
        let name: String
        let url: URL
        let sha256: String
        let size: Int64
    }
    static let model = Pin(
        name: "Qwen3 1.7B",
        url: URL(string: "https://huggingface.co/unsloth/Qwen3-1.7B-GGUF/resolve/d7f544eead698dbd1f15126ef60b45a1e1933222/Qwen3-1.7B-Q4_K_M.gguf")!,
        sha256: "b139949c5bd74937ad8ed8c8cf3d9ffb1e99c866c823204dc42c0d91fa181897",
        size: 1_107_409_472
    )

    /// The engine the signed feed offers for this Mac, when it does.
    struct Offer: Equatable {
        let version: Int
        let url: URL
        let sha256: String
        let size: Int64
    }
    @Published var offered: Offer?

    nonisolated static let identifier = "com.officecommun.search.ai-engine"

    enum State: Equatable {
        case absent
        case downloading(Double)
        case preparing
        case ready
        case failed(String)
    }
    @Published private(set) var state: State = .absent

    // MARK: - where

    private static var folder: URL { Store.folder.appendingPathComponent("AI", isDirectory: true) }
    private static var models: URL {
        if Store.testing, let shared = testModels { return shared }
        return folder.appendingPathComponent("Models", isDirectory: true)
    }
    private static var modelFile: URL { models.appendingPathComponent("\(model.sha256).gguf") }
    private static var engines: URL { folder.appendingPathComponent("Engine", isDirectory: true) }

    /// A test run's stand-ins: an engine built by engine.sh (signed ad-hoc)
    /// and a folder of models shared between test worlds (bench ai engine).
    nonisolated(unsafe) static var testEngine: URL?
    nonisolated(unsafe) static var testModels: URL?

    /// The newest engine kept here.
    private var engineFile: URL? {
        if Store.testing, let test = AIEngine.testEngine { return test }
        let versions = (try? FileManager.default.contentsOfDirectory(atPath: AIEngine.engines.path)) ?? []
        guard let newest = versions.compactMap(Int.init).max() else { return nil }
        let file = AIEngine.engines.appendingPathComponent("\(newest)/search-ai-engine")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
    private var installedVersion: Int? { engineFile.flatMap { Int($0.deletingLastPathComponent().lastPathComponent) } }

    /// Whether this Mac can run it: Apple Silicon, and Search running as
    /// itself rather than translated (an Intel copy on Apple Silicon is told
    /// to get the Apple Silicon one).
    static var supported: Bool {
        #if arch(arm64)
        return true
        #else
        return false
        #endif
    }

    static var translated: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("sysctl.proc_translated", &value, &size, nil, 0) == 0 && value == 1
    }

    /// Worth offering in Settings: supported, and there is something to run.
    var available: Bool {
        AIEngine.supported && (offered != nil || engineFile != nil || (Store.testing && AIEngine.testEngine != nil))
    }

    private init() {
        refreshState()
    }

    func refreshState() {
        if case .downloading = state { return }
        if state == .preparing { return }
        let hasModel = FileManager.default.fileExists(atPath: AIEngine.modelFile.path)
        state = engineFile != nil && hasModel && !(offered.map { $0.version > (installedVersion ?? 0) } ?? false) ? .ready : .absent
    }

    // MARK: - installing

    private var installing: Task<Void, Never>?

    /// What turning it on downloads, for the button.
    var downloadSize: Int64 {
        let modelNeeded = FileManager.default.fileExists(atPath: AIEngine.modelFile.path) ? 0 : AIEngine.model.size
        let engineNeeded = (offered.map { $0.version > (installedVersion ?? 0) } ?? false) ? (offered?.size ?? 0) : 0
        return modelNeeded + engineNeeded
    }

    func install() {
        guard AI.shipped || Store.testing, installing == nil else { return }
        installing = Task { @MainActor in
            defer { installing = nil }
            do {
                try FileManager.default.createDirectory(at: AIEngine.models, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: AIEngine.engines, withIntermediateDirectories: true)
                if let offer = offered, offer.version > (installedVersion ?? 0) {
                    state = .downloading(0)
                    let file = try await AIDownload.fetch(offer.url, size: offer.size, sha256: offer.sha256) { [weak self] done in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(done * Double(offer.size) / Double(max(1, self.downloadSize)))
                    }
                    let place = AIEngine.engines.appendingPathComponent("\(offer.version)", isDirectory: true)
                    try? FileManager.default.removeItem(at: place)
                    try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                    let engine = place.appendingPathComponent("search-ai-engine")
                    try FileManager.default.moveItem(at: file, to: engine)
                    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)
                    guard AIEngine.trusted(engine) else {
                        try? FileManager.default.removeItem(at: place)
                        throw AIDownload.Failure("The engine's signature doesn't hold up.")
                    }
                    // Older ones go.
                    for old in (try? FileManager.default.contentsOfDirectory(atPath: AIEngine.engines.path)) ?? []
                    where Int(old).map({ $0 < offer.version }) ?? true {
                        try? FileManager.default.removeItem(at: AIEngine.engines.appendingPathComponent(old))
                    }
                }
                if !FileManager.default.fileExists(atPath: AIEngine.modelFile.path) {
                    let pin = AIEngine.model
                    let start = Double(downloadSize - pin.size) / Double(max(1, downloadSize))
                    state = .downloading(start)
                    let file = try await AIDownload.fetch(pin.url, size: pin.size, sha256: pin.sha256) { [weak self] done in
                        guard let self, case .downloading = self.state else { return }
                        self.state = .downloading(start + done * (1 - start))
                    }
                    try FileManager.default.moveItem(at: file, to: AIEngine.modelFile)
                    var place = AIEngine.modelFile
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try? place.setResourceValues(values)
                }
                // The first start compiles the engine's graphics code for this
                // Mac, which takes a while once: done now, not on the first page.
                state = .preparing
                try await start()
                state = .ready
            } catch where error is CancellationError || Task.isCancelled {
                // A cancelled download throws URLError(.cancelled), not
                // CancellationError: either way it was Cancel, not a failure.
                state = .absent
            } catch {
                state = .failed(error.localizedDescription)
            }
        }
    }

    func cancelInstall() {
        installing?.cancel()
    }

    func remove() {
        stop()
        installing?.cancel()
        try? FileManager.default.removeItem(at: AIEngine.folder.appendingPathComponent("Models"))
        try? FileManager.default.removeItem(at: AIEngine.engines)
        try? FileManager.default.removeItem(at: AIEngine.folder.appendingPathComponent("Downloads"))
        state = .absent
    }

    // MARK: - checking

    /// The engine is Office Commun's, for its own identifier, signed the way
    /// a release is — or, in a test run, at least its identifier — and it is
    /// sandboxed with nothing added: no network, no file access, no way out.
    nonisolated static func trusted(_ file: URL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let requirement: SecRequirement?
        if Store.testing {
            var made: SecRequirement?
            SecRequirementCreateWithString("identifier \"\(identifier)\"" as CFString, [], &made)
            requirement = made
        } else {
            requirement = Updater.developerID(team: Updater.team, identifier: identifier)
        }
        guard let requirement else { return false }
        let strict = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(code, strict, requirement) == errSecSuccess else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSRequirementInformation | kSecCSSigningInformation), &info) == errSecSuccess,
              let signing = info as? [String: Any],
              let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              entitlements["com.apple.security.app-sandbox"] as? Bool == true
        else { return false }
        // The sandbox and nothing else.
        return entitlements.keys.allSatisfy { $0 == "com.apple.security.app-sandbox" }
    }

    nonisolated static func openModel(_ file: URL) -> Int32? {
        let fd = open(file.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_RDAHEAD, 1)
        var info = stat()
        guard fstat(fd, &info) == 0, Int64(info.st_size) == model.size, (info.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            return nil
        }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 4 << 20)
        var offset: off_t = 0
        while true {
            let count = pread(fd, &buffer, buffer.count, offset)
            if count < 0 { close(fd); return nil }
            if count == 0 { break }
            buffer.withUnsafeBytes { raw in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: raw[0..<count]))
            }
            offset += off_t(count)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard hex == model.sha256 else {
            close(fd)
            return nil
        }
        return fd
    }

    // MARK: - running

    private var pid: pid_t = 0
    private var input: FileHandle?
    private var output: FileHandle?
    private var reader: PipeReader?
    private let ioQueue = DispatchQueue(label: "com.officecommun.search.ai-engine.io", qos: .userInitiated)
    private var readyWaiters: [CheckedContinuation<Void, Error>] = []
    private var ready = false
    private var answering: [Int: AsyncThrowingStream<String, Error>.Continuation] = [:]
    private var nextID = 1
    private var idle: Timer?

    struct NDJSONMessage: Equatable, Sendable {
        var ready: Bool?
        var id: Int?
        var piece: String?
        var done: Bool?
        var error: String?
    }

    struct NDJSONParser: Sendable {
        private struct RawMessage: Decodable {
            let ready: Bool?
            let id: Int?
            let piece: String?
            let done: Bool?
            let error: String?
        }

        private let decoder = JSONDecoder()
        private var carry = Data()
        private var cursor = 0

        mutating func feed(_ data: Data) -> [NDJSONMessage] {
            guard !data.isEmpty else { return [] }
            carry.append(data)
            let count = carry.count
            var messages: [NDJSONMessage] = []
            while cursor < count {
                let nl: Int? = carry.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
                    for i in cursor..<count where base[i] == 0x0A {
                        return i
                    }
                    return nil
                }
                guard let nl else { break }
                let start = cursor
                cursor = nl + 1
                var end = nl
                if end > start, carry[end - 1] == 0x0D { end -= 1 }
                let len = end - start
                guard len > 0 else { continue }
                let decoded: RawMessage? = carry.withUnsafeBytes { raw in
                    let view = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: raw.baseAddress!.advanced(by: start)),
                                    count: len, deallocator: .none)
                    return try? decoder.decode(RawMessage.self, from: view)
                }
                if let m = decoded {
                    messages.append(NDJSONMessage(ready: m.ready, id: m.id, piece: m.piece, done: m.done, error: m.error))
                }
            }
            if cursor == carry.count {
                carry.removeAll(keepingCapacity: true)
                cursor = 0
            } else if cursor >= 4096 {
                carry.removeSubrange(0..<cursor)
                cursor = 0
            }
            return messages
        }
    }

    private final class PipeReader: @unchecked Sendable {
        private let lock = NSLock()
        private let run: Int
        private weak var owner: AIEngine?
        private var parser = NDJSONParser()
        private var continuations: [Int: AsyncThrowingStream<String, Error>.Continuation] = [:]
        private var active = true

        init(run: Int, owner: AIEngine) {
            self.run = run
            self.owner = owner
        }

        func register(_ id: Int, continuation: AsyncThrowingStream<String, Error>.Continuation) {
            lock.lock()
            if active { continuations[id] = continuation }
            lock.unlock()
        }

        func unregister(_ id: Int) {
            lock.lock()
            continuations.removeValue(forKey: id)
            lock.unlock()
        }

        func invalidate() {
            lock.lock()
            active = false
            continuations.removeAll()
            lock.unlock()
        }

        func process(_ data: Data) {
            lock.lock()
            guard active else {
                lock.unlock()
                return
            }
            lock.unlock()
            if data.isEmpty {
                let run = self.run
                let owner = self.owner
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { owner?.handleEOF(run: run) }
                }
                return
            }
            let messages = parser.feed(data)
            guard !messages.isEmpty else { return }
            var coalescedID: Int?
            var coalescedText = ""
            func flushCoalesced() {
                guard let id = coalescedID, !coalescedText.isEmpty else {
                    coalescedID = nil
                    coalescedText.removeAll(keepingCapacity: true)
                    return
                }
                lock.lock()
                let cont = active ? continuations[id] : nil
                lock.unlock()
                cont?.yield(coalescedText)
                coalescedID = nil
                coalescedText.removeAll(keepingCapacity: true)
            }
            var mainEvents: [NDJSONMessage] = []
            for m in messages {
                if m.ready == true {
                    flushCoalesced()
                    mainEvents.append(m)
                } else if let id = m.id, let piece = m.piece {
                    if coalescedID == id {
                        coalescedText += piece
                    } else {
                        flushCoalesced()
                        coalescedID = id
                        coalescedText = piece
                    }
                } else if let id = m.id, let error = m.error {
                    flushCoalesced()
                    lock.lock()
                    let cont = active ? continuations.removeValue(forKey: id) : nil
                    lock.unlock()
                    cont?.finish(throwing: Stopped(why: error))
                    mainEvents.append(m)
                } else if let id = m.id, m.done == true {
                    flushCoalesced()
                    lock.lock()
                    let cont = active ? continuations.removeValue(forKey: id) : nil
                    lock.unlock()
                    cont?.finish()
                    mainEvents.append(m)
                } else if m.error != nil {
                    flushCoalesced()
                    mainEvents.append(m)
                }
            }
            flushCoalesced()
            if !mainEvents.isEmpty {
                let run = self.run
                let owner = self.owner
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { owner?.handleLifecycle(mainEvents, run: run) }
                }
            }
        }
    }

    struct Stopped: LocalizedError {
        let why: String
        var errorDescription: String? { why }
    }

    /// One start at a time: a second question while the model is being
    /// checked waits for the same start.
    private var starting: Task<Void, Error>?
    /// Which run of the engine is the current one: a run that has ended can
    /// still have words on their way, and they are for nobody.
    private var generation = 0

    /// The engine, running and loaded. Started if it isn't.
    private func start() async throws {
        guard AI.shipped || Store.testing else { throw CancellationError() }
        if ready, pid != 0 { return }
        if let starting { return try await starting.value }
        let task = Task { @MainActor in try await self.launch() }
        starting = task
        defer { starting = nil }
        try await task.value
    }

    private func launch() async throws {
        if pid == 0 {
            guard let engine = engineFile else { throw Stopped(why: "The engine isn't installed.") }
            let modelURL = AIEngine.modelFile
            // Checked off the main thread: the model is a gigabyte.
            let checked: (Bool, Int32?) = await Task.detached(priority: .userInitiated) {
                (AIEngine.trusted(engine), AIEngine.openModel(modelURL))
            }.value
            guard checked.0 else {
                if let fd = checked.1 { close(fd) }
                throw Stopped(why: "The engine's signature doesn't hold up. Remove it in Settings › AI and download it again.")
            }
            guard let modelFD = checked.1 else {
                throw Stopped(why: "The model isn't the one Search expects. Remove it in Settings › AI and download it again.")
            }
            defer { close(modelFD) }
            try spawn(engine, modelFD: modelFD)
        }
        // Two minutes to get ready: the first start compiles for this Mac.
        let run = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 120) { [weak self] in
            guard let self, self.generation == run, self.pid != 0, !self.ready else { return }
            self.ended("The engine didn't start.")
        }
        try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Void, Error>) in
            if ready { waiter.resume() } else { readyWaiters.append(waiter) }
        }
    }

    private func spawn(_ engine: URL, modelFD: Int32) throws {
        let toEngine = Pipe(), fromEngine = Pipe()
        let null = open("/dev/null", O_WRONLY)
        defer { if null >= 0 { close(null) } }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_adddup2(&actions, toEngine.fileHandleForReading.fileDescriptor, 0)
        posix_spawn_file_actions_adddup2(&actions, fromEngine.fileHandleForWriting.fileDescriptor, 1)
        posix_spawn_file_actions_adddup2(&actions, null, 2)
        posix_spawn_file_actions_adddup2(&actions, modelFD, 3)
        // Only those four: nothing else Search has open goes with it. Held
        // before its first instruction, to be checked as it is loaded; and
        // answerable for itself, not as Search, with anything macOS asks.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_START_SUSPENDED))
        if let disclaim = AIEngine.disclaim { _ = disclaim(&attributes, 1) }
        let arguments = [engine.path, "--context", "8192"]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var environment: [UnsafeMutablePointer<CChar>?] = [nil]
        var child: pid_t = 0
        let status = posix_spawn(&child, engine.path, &actions, &attributes, &argv, &environment)
        toEngine.fileHandleForReading.closeFile()
        fromEngine.fileHandleForWriting.closeFile()
        guard status == 0 else { throw Stopped(why: "The engine couldn't be started.") }
        // The process as the system loaded it, before it runs a thing.
        guard AIEngine.trustedRunning(child) else {
            kill(child, SIGKILL)
            var reaped: Int32 = 0
            waitpid(child, &reaped, 0)
            throw Stopped(why: "The engine's signature doesn't hold up. Remove it in Settings › AI and download it again.")
        }
        kill(child, SIGCONT)
        pid = child
        generation += 1
        let run = generation
        // A write to an engine that has just died fails, rather than taking
        // Search down with it.
        _ = fcntl(toEngine.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        input = toEngine.fileHandleForWriting
        output = fromEngine.fileHandleForReading
        let pipeReader = PipeReader(run: run, owner: self)
        reader = pipeReader
        let queue = ioQueue
        output?.readabilityHandler = { handle in
            let data = handle.availableData
            queue.async { pipeReader.process(data) }
        }
    }

    /// responsibility_spawnattrs_setdisclaim, where the system has it.
    nonisolated(unsafe) private static let disclaim: (@convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32).self)
    }()

    /// The started engine, checked as a running process: the same
    /// requirement and entitlements as the file (see `trusted`).
    nonisolated static func trustedRunning(_ pid: pid_t) -> Bool {
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
              let code
        else { return false }
        var requirement: SecRequirement?
        if Store.testing {
            SecRequirementCreateWithString("identifier \"\(identifier)\"" as CFString, [], &requirement)
        } else {
            requirement = Updater.developerID(team: Updater.team, identifier: identifier)
        }
        guard let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { return false }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return false }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSRequirementInformation | kSecCSSigningInformation), &info) == errSecSuccess,
              let signing = info as? [String: Any],
              let entitlements = signing[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              entitlements["com.apple.security.app-sandbox"] as? Bool == true
        else { return false }
        return entitlements.keys.allSatisfy { $0 == "com.apple.security.app-sandbox" }
    }

    private func handleEOF(run: Int) {
        guard run == generation else { return }
        ended("The engine stopped.")
    }

    private func handleLifecycle(_ events: [NDJSONMessage], run: Int) {
        guard run == generation else { return }
        for message in events {
            if message.ready == true {
                ready = true
                readyWaiters.forEach { $0.resume() }
                readyWaiters = []
            } else if let id = message.id, message.error != nil || message.done == true {
                answering[id] = nil
            } else if let error = message.error {
                ended(error)
                return
            }
        }
    }

    private func ended(_ why: String) {
        output?.readabilityHandler = nil
        reader?.invalidate()
        reader = nil
        if pid != 0 {
            kill(pid, SIGKILL)
            var status: Int32 = 0
            waitpid(pid, &status, 0)
        }
        pid = 0
        ready = false
        generation += 1
        input = nil
        output = nil
        readyWaiters.forEach { $0.resume(throwing: Stopped(why: why)) }
        readyWaiters = []
        answering.values.forEach { $0.finish(throwing: Stopped(why: why)) }
        answering = [:]
    }

    func stop() {
        idle?.invalidate()
        guard pid != 0 else { return }
        ended("Stopped.")
    }

    /// An answer from the model here, a piece at a time.
    func stream(system: String, messages: [AIMessage]) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let id = nextID
            nextID += 1
            let task = Task { @MainActor [weak self] in
                guard let self else { return continuation.finish() }
                do {
                    try await self.start()
                    self.rest()
                    // Starting ignores cancellation: an answer given up on
                    // while the engine started is not asked for.
                    try Task.checkCancellation()
                    self.answering[id] = continuation
                    self.reader?.register(id, continuation: continuation)
                    let request: [String: Any] = [
                        "id": id, "system": system, "max_tokens": 768, "temperature": 0.2,
                        "messages": messages.map { ["role": $0.role.rawValue, "content": $0.text] },
                    ]
                    var line = try JSONSerialization.data(withJSONObject: request)
                    line.append(0x0A)
                    try self.input?.write(contentsOf: line)
                } catch {
                    self.answering.removeValue(forKey: id)
                    self.reader?.unregister(id)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { [weak self] _ in
                task.cancel()
                Task { @MainActor in
                    guard let self else { return }
                    self.reader?.unregister(id)
                    guard self.answering.removeValue(forKey: id) != nil else { return }
                    try? self.input?.write(contentsOf: Data("{\"stop\":\(id)}\n".utf8))
                }
            }
        }
    }

    /// Five minutes after the last question, the engine goes.
    private func rest() {
        idle?.invalidate()
        idle = Timer.scheduledTimer(withTimeInterval: 300, repeats: false) { _ in
            MainActor.assumeIsolated {
                guard AIEngine.shared.answering.isEmpty else { return AIEngine.shared.rest() }
                AIEngine.shared.stop()
            }
        }
    }

    /// For the bench: whether the engine is running, and ready.
    var running: (pid: Int32, ready: Bool) { (pid, ready) }
}

/// A download of something pinned: its size and SHA-256 known beforehand,
/// checked as it arrives; kept only when both match.
enum AIDownload {
    struct Failure: LocalizedError {
        let why: String
        init(_ why: String) { self.why = why }
        var errorDescription: String? { why }
    }

    @MainActor
    static func fetch(_ url: URL, size: Int64, sha256: String,
                      configuration customConfiguration: URLSessionConfiguration? = nil,
                      progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        guard url.scheme?.lowercased() == "https" else { throw Failure("Not a secure address.") }
        let folder = Store.folder.appendingPathComponent("AI/Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) {
            let important = values.volumeAvailableCapacityForImportantUsage ?? 0
            let available = values.volumeAvailableCapacity.map(Int64.init) ?? 0
            let free = max(important, available)
            if free > 0 && free < size + size / 10 {
                throw Failure("There isn't enough free space on this Mac (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) needed).")
            }
        }
        let file = folder.appendingPathComponent(UUID().uuidString)
        let configuration: URLSessionConfiguration
        if let customConfiguration {
            configuration = customConfiguration
        } else {
            let ephemeral = URLSessionConfiguration.ephemeral
            ephemeral.timeoutIntervalForRequest = 60
            ephemeral.timeoutIntervalForResource = 3 * 3600
            ProxyNetwork.stamp(ephemeral)
            configuration = ephemeral
        }
        let queue = OperationQueue()
        queue.name = "com.officecommun.search.ai.download"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        let watcher = StreamWatcher(file: file, size: size, sha256: sha256, progress: progress)
        let session = URLSession(configuration: configuration, delegate: watcher, delegateQueue: queue)
        let dataTask = session.dataTask(with: url)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                watcher.start(task: dataTask, session: session, continuation: continuation)
            }
        } onCancel: {
            watcher.cancel()
        }
    }

    private final class StreamWatcher: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let file: URL
        private let size: Int64
        private let sha256: String
        private let progress: @MainActor (Double) -> Void
        private var fd: Int32 = -1
        private var hasher = SHA256()
        private var written: Int64 = 0
        private var lastReported: Double = -1
        private var lastReportTime: TimeInterval = 0
        private var continuation: CheckedContinuation<URL, Error>?
        private var task: URLSessionDataTask?
        private var session: URLSession?
        private var finished = false
        private var failure: Error?

        init(file: URL, size: Int64, sha256: String, progress: @escaping @MainActor (Double) -> Void) {
            self.file = file
            self.size = size
            self.sha256 = sha256
            self.progress = progress
        }

        func start(task: URLSessionDataTask, session: URLSession, continuation: CheckedContinuation<URL, Error>) {
            lock.lock()
            if finished || failure != nil {
                finished = true
                let err = failure ?? CancellationError()
                lock.unlock()
                session.invalidateAndCancel()
                continuation.resume(throwing: err)
                return
            }
            self.task = task
            self.session = session
            self.continuation = continuation
            lock.unlock()
            task.resume()
        }

        func cancel() {
            lock.lock()
            let t = task
            if !finished {
                failure = CancellationError()
            }
            lock.unlock()
            t?.cancel()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(request.url?.scheme?.lowercased() == "https" ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? false else {
                lock.lock()
                if failure == nil { failure = Failure("The download was refused.") }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            let opened = open(file.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o600)
            guard opened >= 0 else {
                lock.lock()
                if failure == nil { failure = Failure("Couldn't create the download file.") }
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            lock.lock()
            fd = opened
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            guard !finished, fd >= 0 else {
                lock.unlock()
                return
            }
            let nextTotal = written + Int64(data.count)
            if nextTotal > size + 1024 {
                if failure == nil { failure = Failure("What arrived isn't what was expected, so it was deleted.") }
                lock.unlock()
                dataTask.cancel()
                return
            }
            let targetFD = fd
            let writeOK: Bool = data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return true }
                var offset = 0
                let total = raw.count
                while offset < total {
                    let n = Darwin.write(targetFD, base.advanced(by: offset), total - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    offset += n
                }
                hasher.update(bufferPointer: raw)
                return true
            }
            if !writeOK {
                if failure == nil { failure = Failure("Couldn't write the download.") }
                lock.unlock()
                dataTask.cancel()
                return
            }
            written = nextTotal
            let done = min(1, Double(written) / Double(max(1, size)))
            let now = ProcessInfo.processInfo.systemUptime
            let shouldReport = done >= 1.0 || lastReported < 0 || (done - lastReported) >= 0.005 || (now - lastReportTime) >= 0.1
            if shouldReport {
                lastReported = done
                lastReportTime = now
            }
            let report = progress
            lock.unlock()
            if shouldReport {
                Task { @MainActor in report(done) }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            guard !finished else {
                lock.unlock()
                return
            }
            finished = true
            if fd >= 0 {
                close(fd)
                fd = -1
            }
            let cont = continuation
            continuation = nil
            self.task = nil
            let sess = self.session
            self.session = nil
            let priorFailure = failure
            let finalWritten = written
            let finalHex = error == nil && priorFailure == nil
                ? hasher.finalize().map { String(format: "%02x", $0) }.joined()
                : nil
            lock.unlock()
            sess?.finishTasksAndInvalidate()
            if let priorFailure {
                try? FileManager.default.removeItem(at: file)
                cont?.resume(throwing: priorFailure)
                return
            }
            if let error {
                try? FileManager.default.removeItem(at: file)
                cont?.resume(throwing: error)
                return
            }
            guard finalWritten == size, finalHex == sha256 else {
                try? FileManager.default.removeItem(at: file)
                cont?.resume(throwing: Failure("What arrived isn't what was expected, so it was deleted."))
                return
            }
            cont?.resume(returning: file)
        }
    }
}
