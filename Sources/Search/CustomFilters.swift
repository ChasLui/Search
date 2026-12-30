import CryptoKit
import Foundation
import WebKit

@MainActor
final class CustomFilters: ObservableObject {
    static let shared = CustomFilters()
    nonisolated static let identifierPrefix = "office-shield-custom-"
    private static let manifestKey = "shield.customLists"
    private static let validatorsKey = "shield.listValidators"
    private static let day: TimeInterval = 24 * 60 * 60
    private static let maxConcurrentDownloads = 4
    private nonisolated static let sizeLimit = 50_000_000

    struct Validator: Codable, Equatable, Sendable {
        var etag: String?
        var lastModified: String?
        var sha256: String?
    }

    enum FetchOutcome: Sendable {
        case notModified(etag: String?, lastModified: String?)
        case updated(Data, etag: String?, lastModified: String?)
    }

    private struct DownloadWriteResult: Sendable {
        let wrote: Bool
        let validator: Validator
        let modified: Date?
    }

    @Published private(set) var enabled: Bool
    @Published private(set) var myFilters: String
    @Published private(set) var lists: [String]
    @Published private(set) var ruleCount = 0
    @Published private(set) var skippedCount = 0
    @Published private(set) var trouble: String?
    @Published private(set) var listTrouble: [String: String] = [:]
    @Published private(set) var lastUpdated: [String: Date] = [:]
    @Published private(set) var refreshing = false
    @Published private(set) var compiling = false

    private let settings: UserDefaults
    private let cache: URL
    private let store: WKContentRuleListStore?
    private let shield: Shield
    private let onPrepare: () -> Void
    private let conditionalFetch: (URL, Validator?) async throws -> FetchOutcome
    private var attempts: [String: Double]
    private var validators: [String: Validator]
    private var compilation: Task<Void, Never>?
    private var startupManifest: Manifest?
    private var installed: [String: WKContentRuleList] = [:]
    private var revision = 0
    private var refresh: Task<Void, Never>?
    private var nextRefresh: Task<Void, Never>?

    private convenience init() {
        self.init(settings: Store.settings, cache: Store.file("Shield Filters"),
                  store: WKContentRuleListStore.default(), shield: .shared)
    }

    convenience init(settings: UserDefaults, cache: URL, store: WKContentRuleListStore?, shield: Shield,
                     onPrepare: @escaping () -> Void = {},
                     fetch: ((URL) async throws -> Data)? = nil) {
        let wrapped: (URL, Validator?) async throws -> FetchOutcome
        if let fetch {
            wrapped = { url, _ in
                .updated(try await fetch(url), etag: nil, lastModified: nil)
            }
        } else {
            wrapped = CustomFilters.downloadConditional
        }
        self.init(conditionalFetch: wrapped, settings: settings, cache: cache, store: store, shield: shield, onPrepare: onPrepare)
    }

    init(conditionalFetch: @escaping (URL, Validator?) async throws -> FetchOutcome,
         settings: UserDefaults, cache: URL, store: WKContentRuleListStore?, shield: Shield,
         onPrepare: @escaping () -> Void = {}) {
        self.settings = settings
        self.cache = cache
        self.store = store
        self.shield = shield
        self.onPrepare = onPrepare
        self.conditionalFetch = conditionalFetch
        enabled = settings.bool(forKey: "shield.custom")
        myFilters = settings.string(forKey: "shield.myFilters") ?? ""
        lists = (settings.stringArray(forKey: "shield.lists") ?? []).filter {
            Self.subscriptionURL($0) != nil
        }
        attempts = settings.dictionary(forKey: "shield.listAttempts") as? [String: Double] ?? [:]
        validators = settings.data(forKey: Self.validatorsKey)
            .flatMap { try? PropertyListDecoder().decode([String: Validator].self, from: $0) } ?? [:]
    }

    func start() {
        guard enabled else { return }
        for list in lists { lastUpdated[list] = cachedDate(for: list) }
        if let data = settings.data(forKey: Self.manifestKey),
           let manifest = try? PropertyListDecoder().decode(Manifest.self, from: data),
           manifest.fingerprint == inputs().fingerprint {
            startupManifest = manifest
            shield.setRestoringCustomFilters(true)
        }
        compile()
        if startupManifest == nil { update(force: false) }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        enabled = value
        settings.set(value, forKey: "shield.custom")
        if value {
            start()
        } else {
            revision += 1
            nextRefresh?.cancel()
            refresh?.cancel()
            refresh = nil
            refreshing = false
            compiling = false
            installed.removeAll()
            shield.setCustomList([])
            finishStartupLookup()
        }
    }

    func save(_ text: String) {
        guard text != myFilters else { return }
        myFilters = text
        settings.set(text, forKey: "shield.myFilters")
        compile()
    }

    nonisolated static func subscriptionURL(_ text: String) -> URL? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: value), parts.scheme?.lowercased() == "https",
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = "https"
        parts.host = host
        parts.fragment = nil
        if parts.port == 443 { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        return parts.url
    }

    func add(_ url: URL) {
        add([url])
    }

    func add(_ urls: [URL]) {
        var seen = Set(lists)
        let new = urls.compactMap { Self.subscriptionURL($0.absoluteString)?.absoluteString }
            .filter { seen.insert($0).inserted }
        guard !new.isEmpty else { return }
        lists.append(contentsOf: new)
        settings.set(lists, forKey: "shield.lists")
        compile()
        update(force: false)
    }

    func remove(_ list: String) {
        guard let index = lists.firstIndex(of: list) else { return }
        lists.remove(at: index)
        settings.set(lists, forKey: "shield.lists")
        attempts[list] = nil
        settings.set(attempts, forKey: "shield.listAttempts")
        validators[list] = nil
        saveValidators()
        listTrouble[list] = nil
        lastUpdated[list] = nil
        try? FileManager.default.removeItem(at: cacheFile(for: list))
        compile()
        scheduleRefresh()
    }

    private func saveValidators() {
        if validators.isEmpty {
            settings.removeObject(forKey: Self.validatorsKey)
        } else if let data = try? PropertyListEncoder().encode(validators) {
            settings.set(data, forKey: Self.validatorsKey)
        }
    }

    func updateNow() { update(force: true) }

    private func update(force: Bool) {
        guard enabled, refresh == nil else { return }
        let cutoff = Date().timeIntervalSince1970 - Self.day
        let due = lists.filter { force || (attempts[$0] ?? 0) <= cutoff }
        guard !due.isEmpty else { scheduleRefresh(); return }
        nextRefresh?.cancel()
        refreshing = true
        refresh = Task {
            let nowStamp = Date().timeIntervalSince1970
            for list in due where lists.contains(list) && Self.subscriptionURL(list) != nil {
                attempts[list] = nowStamp
            }
            settings.set(attempts, forKey: "shield.listAttempts")

            var changed = false
            var validatorsChanged = false
            var nextIndex = 0

            await withTaskGroup(of: (String, Result<DownloadWriteResult, Error>).self) { group in
                @MainActor func enqueueNext() {
                    while nextIndex < due.count {
                        let list = due[nextIndex]
                        nextIndex += 1
                        guard lists.contains(list), let url = Self.subscriptionURL(list) else { continue }
                        let target = cacheFile(for: list)
                        let cacheDir = cache
                        let existingValidator = FileManager.default.fileExists(atPath: target.path) ? validators[list] : nil
                        let fetchFn = self.conditionalFetch
                        group.addTask { @MainActor in
                            do {
                                let outcome = try await fetchFn(url, existingValidator)
                                guard !Task.isCancelled else { return (list, .failure(CancellationError())) }
                                switch outcome {
                                case .notModified(let etag, let lastModified):
                                    let modified = try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                                    let updatedValidator = Validator(
                                        etag: etag ?? existingValidator?.etag,
                                        lastModified: lastModified ?? existingValidator?.lastModified,
                                        sha256: existingValidator?.sha256
                                    )
                                    return (list, .success(DownloadWriteResult(wrote: false, validator: updatedValidator, modified: modified)))
                                case .updated(let data, let etag, let lastModified):
                                    let stored = try await Task.detached(priority: .utility) {
                                        try Self.validateAndStore(
                                            data: data,
                                            to: target,
                                            in: cacheDir,
                                            existingSHA: existingValidator?.sha256
                                        )
                                    }.value
                                    let updatedValidator = Validator(
                                        etag: etag,
                                        lastModified: lastModified,
                                        sha256: stored.sha256
                                    )
                                    return (list, .success(DownloadWriteResult(wrote: stored.wrote, validator: updatedValidator, modified: stored.modified)))
                                }
                            } catch {
                                return (list, .failure(error))
                            }
                        }
                        return
                    }
                }

                for _ in 0..<min(Self.maxConcurrentDownloads, due.count) {
                    enqueueNext()
                }

                while let (list, result) = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        return
                    }
                    if lists.contains(list) {
                        switch result {
                        case .success(let info):
                            if info.wrote { changed = true }
                            if validators[list] != info.validator {
                                validators[list] = info.validator
                                validatorsChanged = true
                            }
                            lastUpdated[list] = info.modified ?? cachedDate(for: list)
                            listTrouble[list] = nil
                        case .failure(let error):
                            if !(error is CancellationError) {
                                listTrouble[list] = error.localizedDescription
                            }
                        }
                    }
                    enqueueNext()
                }
            }
            guard !Task.isCancelled else { return }
            if validatorsChanged { saveValidators() }
            if changed { compile() }
            refresh = nil
            refreshing = false
            scheduleRefresh()
        }
    }

    private func scheduleRefresh() {
        nextRefresh?.cancel()
        guard enabled, refresh == nil,
              let earliest = lists.map({ attempts[$0] ?? 0 }).min() else { return }
        let seconds = max(0, earliest + Self.day - Date().timeIntervalSince1970)
        nextRefresh = Task {
            do { try await Task.sleep(for: .seconds(min(Self.day, seconds))) }
            catch { return }
            nextRefresh = nil
            update(force: false)
        }
    }

    private func cacheFile(for list: String) -> URL {
        cache.appendingPathComponent(Self.hash(Data(list.utf8)))
    }

    private func cachedDate(for list: String) -> Date? {
        try? cacheFile(for: list).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private struct Fingerprint: Codable, Equatable {
        struct Subscription: Codable, Equatable {
            let url: String
            let modified: Date?
            let size: Int?
            let fileNumber: UInt64?
        }

        // Bump when conversion changes so an old WebKit list is rebuilt.
        var format = 4
        let textHash: String
        let subscriptions: [Subscription]
    }

    private struct Manifest: Codable {
        let fingerprint: Fingerprint
        let identifiers: [String]
        let count: Int
        let skipped: Int
        let responses: FilterResponses
    }

    private func inputs() -> (files: [URL], fingerprint: Fingerprint) {
        let files = lists.map(cacheFile)
        let subscriptions = zip(lists, files).map { url, file in
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
            return Fingerprint.Subscription(url: url, modified: attributes?[.modificationDate] as? Date,
                                            size: (attributes?[.size] as? NSNumber)?.intValue,
                                            fileNumber: (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value)
        }
        return (files, Fingerprint(textHash: Self.hash(Data(myFilters.utf8)), subscriptions: subscriptions))
    }

    private func restore(_ manifest: Manifest) async -> [WKContentRuleList]? {
        guard let store, Set(manifest.identifiers).count == manifest.identifiers.count else { return nil }
        for identifier in manifest.identifiers where !identifier.hasPrefix(Self.identifierPrefix) {
            return nil
        }
        var ordered = Array<WKContentRuleList?>(repeating: nil, count: manifest.identifiers.count)
        await withTaskGroup(of: (Int, WKContentRuleList?).self) { group in
            for (index, identifier) in manifest.identifiers.enumerated() {
                group.addTask { @MainActor in
                    (index, try? await store.contentRuleList(forIdentifier: identifier))
                }
            }
            for await (index, list) in group {
                ordered[index] = list
            }
        }
        var lists: [WKContentRuleList] = []
        lists.reserveCapacity(ordered.count)
        for list in ordered {
            guard let list else { return nil }
            lists.append(list)
        }
        return lists
    }

    private func finishStartupLookup() {
        guard startupManifest != nil else { return }
        startupManifest = nil
        shield.setRestoringCustomFilters(false)
        if enabled { update(force: false) }
    }

    private func install(_ lists: [WKContentRuleList], count: Int, skipped: Int, responses: FilterResponses, removeStale: Bool = false) async {
        installed = Dictionary(uniqueKeysWithValues: lists.map { ($0.identifier, $0) })
        shield.setCustomList(lists, responses: responses)
        if removeStale, let store {
            let identifiers = Set(installed.keys)
            for old in await store.availableIdentifiers() ?? []
                where old.hasPrefix(Self.identifierPrefix) && !identifiers.contains(old) {
                try? await store.removeContentRuleList(forIdentifier: old)
            }
        }
        ruleCount = count
        skippedCount = skipped
        trouble = nil
    }

    private struct Prepared: Sendable {
        struct Chunk: Sendable {
            let json: String
            let identifier: String
        }

        let count: Int
        let skipped: Int
        let responses: FilterResponses
        let chunks: [Chunk]

        init(text: String, files: [URL]) throws {
            let texts = [text] + files.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
            let result = FilterRules.convertToJSONChunks(texts)
            count = result.count
            skipped = result.skipped
            responses = result.responses
            chunks = result.chunks.enumerated().map { index, data in
                let identifier = CustomFilters.identifierPrefix + CustomFilters.hash(data) + "-\(index + 1)"
                return Chunk(json: String(decoding: data, as: UTF8.self), identifier: identifier)
            }
        }
    }

    private func compile() {
        guard enabled else { return }
        revision += 1
        guard compilation == nil else { return }
        // Run one compile at a time so an obsolete job cannot remove the
        // identifiers just written by a newer job.
        compilation = Task {
            defer {
                compilation = nil
                compiling = false
            }
            prepare: while enabled {
                let current = revision
                let text = myFilters
                let (files, fingerprint) = inputs()
                if let manifest = startupManifest {
                    let restored = manifest.fingerprint == fingerprint ? await restore(manifest) : nil
                    guard current == revision else { continue }
                    if let restored {
                        await install(restored, count: manifest.count, skipped: manifest.skipped, responses: manifest.responses)
                    }
                    finishStartupLookup()
                    guard current == revision else { continue }
                    if restored != nil { break }
                }
                do {
                    if !compiling { compiling = true }
                    onPrepare()
                    let prepared = try await Task.detached(priority: .utility) {
                        try Prepared(text: text, files: files)
                    }.value
                    guard current == revision else { continue }
                    let chunks = prepared.chunks
                    let lists: [WKContentRuleList]
                    if chunks.count <= 1 {
                        var single: [WKContentRuleList] = []
                        for chunk in chunks {
                            single.append(try await compiledList(chunk))
                            guard current == revision else { continue prepare }
                        }
                        lists = single
                    } else {
                        lists = try await withThrowingTaskGroup(of: (Int, WKContentRuleList).self) { group in
                            for (index, chunk) in chunks.enumerated() {
                                group.addTask { @MainActor in
                                    (index, try await self.compiledList(chunk))
                                }
                            }
                            var ordered = Array<WKContentRuleList?>(repeating: nil, count: chunks.count)
                            for try await (index, list) in group {
                                ordered[index] = list
                            }
                            return ordered.compactMap { $0 }
                        }
                        guard current == revision else { continue prepare }
                    }
                    let manifest = Manifest(fingerprint: fingerprint, identifiers: lists.map(\.identifier),
                                            count: prepared.count, skipped: prepared.skipped, responses: prepared.responses)
                    if let data = try? PropertyListEncoder().encode(manifest) {
                        settings.set(data, forKey: Self.manifestKey)
                    }
                    await install(lists, count: prepared.count, skipped: prepared.skipped, responses: prepared.responses, removeStale: true)
                } catch {
                    guard current == revision else { continue }
                    trouble = error.localizedDescription
                }
                if current == revision { break }
            }
        }
    }

    private func compiledList(_ chunk: Prepared.Chunk) async throws -> WKContentRuleList {
        if let current = installed[chunk.identifier] { return current }
        guard let store else { throw FilterError.noRuleStore }
        if let found = try? await store.contentRuleList(forIdentifier: chunk.identifier) {
            return found
        }
        guard let list = try await store.compileContentRuleList(forIdentifier: chunk.identifier, encodedContentRuleList: chunk.json) else {
            throw FilterError.noCompiledList
        }
        return list
    }

    private nonisolated static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private enum FilterError: LocalizedError {
        case refused, tooLarge, encoding, noRuleStore, noCompiledList

        var errorDescription: String? {
            switch self {
            case .refused: return "The server refused the HTTPS download"
            case .tooLarge: return "Filter lists can be up to 50 MB"
            case .encoding: return "The list isn't UTF-8 text"
            case .noRuleStore: return "WebKit has nowhere to compile custom filters"
            case .noCompiledList: return "WebKit did not return the compiled custom filters"
            }
        }
    }

    private nonisolated static var downloadSession: URLSession {
        ProxyNetwork.kept("custom-filters") {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 60
            config.httpShouldSetCookies = false
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.httpMaximumConnectionsPerHost = 4
            ProxyNetwork.stamp(config)
            return URLSession(configuration: config)
        }
    }

    private nonisolated static func validateAndStore(
        data: Data,
        to target: URL,
        in cacheDir: URL,
        existingSHA: String?
    ) throws -> (wrote: Bool, sha256: String, modified: Date?) {
        if data.count > sizeLimit { throw FilterError.tooLarge }
        guard isValidUTF8(data) else { throw FilterError.encoding }
        let digest = hash(data)
        if let existingSHA, existingSHA == digest, FileManager.default.fileExists(atPath: target.path) {
            let modified = try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (false, digest, modified)
        }
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try data.write(to: target, options: .atomic)
        let modified = try? target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return (true, digest, modified)
    }

    private nonisolated static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return true }
            var i = 0
            let n = raw.count
            while i < n {
                let b0 = base[i]
                if b0 < 0x80 {
                    i += 1
                } else if b0 >= 0xC2 && b0 <= 0xDF {
                    guard i + 1 < n, (base[i + 1] & 0xC0) == 0x80 else { return false }
                    i += 2
                } else if b0 == 0xE0 {
                    guard i + 2 < n, base[i + 1] >= 0xA0 && base[i + 1] <= 0xBF, (base[i + 2] & 0xC0) == 0x80 else { return false }
                    i += 3
                } else if (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF) {
                    guard i + 2 < n, (base[i + 1] & 0xC0) == 0x80, (base[i + 2] & 0xC0) == 0x80 else { return false }
                    i += 3
                } else if b0 == 0xED {
                    guard i + 2 < n, base[i + 1] >= 0x80 && base[i + 1] <= 0x9F, (base[i + 2] & 0xC0) == 0x80 else { return false }
                    i += 3
                } else if b0 == 0xF0 {
                    guard i + 3 < n, base[i + 1] >= 0x90 && base[i + 1] <= 0xBF, (base[i + 2] & 0xC0) == 0x80, (base[i + 3] & 0xC0) == 0x80 else { return false }
                    i += 4
                } else if b0 >= 0xF1 && b0 <= 0xF3 {
                    guard i + 3 < n, (base[i + 1] & 0xC0) == 0x80, (base[i + 2] & 0xC0) == 0x80, (base[i + 3] & 0xC0) == 0x80 else { return false }
                    i += 4
                } else if b0 == 0xF4 {
                    guard i + 3 < n, base[i + 1] >= 0x80 && base[i + 1] <= 0x8F, (base[i + 2] & 0xC0) == 0x80, (base[i + 3] & 0xC0) == 0x80 else { return false }
                    i += 4
                } else {
                    return false
                }
            }
            return true
        }
    }

    nonisolated static func downloadConditional(_ url: URL, validator: Validator?) async throws -> FetchOutcome {
        let watcher = DownloadWatcher()
        var request = URLRequest(url: url)
        if let etag = validator?.etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = validator?.lastModified, !lastModified.isEmpty {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        let result: (URL, URLResponse)
        do {
            result = try await downloadSession.download(for: request, delegate: watcher)
        } catch {
            if watcher.exceededLimit { throw FilterError.tooLarge }
            throw error
        }
        let (file, response) = result
        defer { try? FileManager.default.removeItem(at: file) }
        guard let http = response as? HTTPURLResponse,
              response.url?.scheme?.lowercased() == "https" else { throw FilterError.refused }
        if http.statusCode == 304 {
            return .notModified(
                etag: http.value(forHTTPHeaderField: "ETag") ?? validator?.etag,
                lastModified: http.value(forHTTPHeaderField: "Last-Modified") ?? validator?.lastModified
            )
        }
        guard (200..<300).contains(http.statusCode) else { throw FilterError.refused }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= sizeLimit else { throw FilterError.tooLarge }
        let data = try Data(contentsOf: file)
        return .updated(
            data,
            etag: http.value(forHTTPHeaderField: "ETag"),
            lastModified: http.value(forHTTPHeaderField: "Last-Modified")
        )
    }

    private nonisolated static func download(_ url: URL) async throws -> Data {
        switch try await downloadConditional(url, validator: nil) {
        case .updated(let data, _, _): return data
        case .notModified: return Data()
        }
    }

    private final class DownloadWatcher: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var tooLarge = false

        var exceededLimit: Bool { lock.withLock { tooLarge } }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            guard let url = request.url, CustomFilters.subscriptionURL(url.absoluteString) != nil else {
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            if totalBytesWritten > Int64(CustomFilters.sizeLimit) || totalBytesExpectedToWrite > Int64(CustomFilters.sizeLimit) {
                lock.withLock { tooLarge = true }
                downloadTask.cancel()
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    }
}
