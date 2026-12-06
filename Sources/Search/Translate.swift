import AppKit
import Combine
import NaturalLanguage
import SwiftUI
import Translation
import WebKit

// Translate Page, on this Mac only (idea 131).
//
// A script in Search's own world — never the page's — reads the page's
// words: text, and the title, alt, placeholder and aria-label attributes,
// in the page, its open shadow roots and every frame, other sites' frames
// included (each frame gets the script of its own, see TranslateRelay).
// Code, fields, editable areas and whatever the page marks translate="no"
// or .notranslate are left alone. The words go to Apple's Translation
// framework, which runs its models on this Mac once a language is
// downloaded; nothing in this path touches the network. What comes back
// is put in the same text nodes and attributes: no element is added or
// removed, so pages that hold on to their nodes (React and the like) keep
// working, and Show Original puts back exactly what was there.
//
// Order: what is on screen first, in slices, each put back as it comes.
// A paragraph's inline text goes as one sentence, its links and bold
// marked with [1], [2]… so each piece goes back to its own node; when the
// translation loses a mark, the pieces go one by one instead. A string
// seen twice is translated once. Each block long enough to tell is
// checked for its own language: an English quote on a French page stays
// as it is, a German one is translated from German. What the page adds
// later (a MutationObserver) follows, until Show Original, the next page,
// or the tab going to sleep.
//
// Off unless switched on in Settings › General, and not there before
// macOS 15. A private tab can translate; nothing it does is remembered.

/// What a tab's translation is doing, for the sign beside its title.
struct TranslationMark: Equatable {
    enum Phase: Equatable {
        case working
        case done
        case failed(String)
    }
    enum Issue: Equatable {
        case unidentified, needsMac15, needsWindow
        case already(String), unsupported(String?, String), download(String?)
    }
    /// The page's language, once known (a minimal identifier: "fr").
    var from: String?
    var to: String
    var phase: Phase
    var issue: Issue? = nil

    var failed: Bool { if case .failed = phase { return true } else { return false } }
}

@MainActor
final class PageTranslator {
    /// The languages translated as their pages open (Settings lists them).
    static let alwaysKey = "translate.always"

    /// macOS 15 has the framework's sessions; before, the feature isn't there.
    static var available: Bool {
        if #available(macOS 15, *) { return true }
        return false
    }
    static var enabled: Bool { available }

    /// Test runs only: a stand-in that marks each string instead of
    /// translating it, to test the page side without a language downloaded.
    static var fake: Bool { Store.testing && ProcessInfo.processInfo.environment["SEARCH_TRANSLATE_FAKE"] != nil }

    /// The language you read: the Mac's first preferred language.
    nonisolated static var reader: Locale.Language {
        Locale.Language(identifier: Locale.preferredLanguages.first ?? "en")
    }

    static var preferredTarget: Locale.Language {
        let choice = Shared.prefs.translateTarget
        return choice.isEmpty ? reader : Locale.Language(identifier: choice)
    }

    /// The stable English name used by diagnostics and the bench protocol.
    nonisolated static func name(_ code: String) -> String {
        name(code, locale: Locale(identifier: "en"))
    }

    nonisolated private static func name(_ code: String, locale: Locale) -> String {
        let language = Locale.Language(identifier: code)
        if language.script != nil, let full = locale.localizedString(forIdentifier: code) { return full }
        return locale.localizedString(forLanguageCode: language.languageCode?.identifier ?? code) ?? code
    }

    /// Names shown in the interface follow its language, not the translation target.
    static func displayName(_ code: String) -> String { name(code, locale: Language.shared.locale) }

    /// How a language is kept and compared: its code, with its script
    /// where it has one of its own (zh-Hans), never its region.
    nonisolated static func code(_ language: Locale.Language) -> String {
        let base = language.languageCode?.identifier ?? language.minimalIdentifier
        if let script = language.script?.identifier, base == "zh" || base == "sr" { return "\(base)-\(script)" }
        return base
    }

    nonisolated static func same(_ a: Locale.Language, _ b: Locale.Language) -> Bool {
        guard a.languageCode == b.languageCode else { return false }
        guard let x = a.script, let y = b.script else { return true }
        return x == y
    }

    // MARK: - starting and stopping

    @MainActor
    private final class SharedLRUCache {
        private final class Node {
            let key: String
            var value: String
            var cost: Int
            var prev: Node?
            weak var next: Node?
            init(key: String, value: String, cost: Int) {
                self.key = key
                self.value = value
                self.cost = cost
            }
        }

        private let maxEntries: Int
        private let maxBytes: Int
        private var map: [String: Node] = [:]
        private var head: Node?
        private var tail: Node?
        private var totalBytes = 0

        init(maxEntries: Int = 4096, maxBytes: Int = 2 << 20) {
            self.maxEntries = maxEntries
            self.maxBytes = maxBytes
        }

        var count: Int { map.count }

        func get(_ key: String) -> String? {
            guard let node = map[key] else { return nil }
            moveToHead(node)
            return node.value
        }

        func set(_ value: String, for key: String) {
            let cost = key.utf8.count + value.utf8.count
            if cost > maxBytes { return }
            if let existing = map[key] {
                totalBytes -= existing.cost
                existing.value = value
                existing.cost = cost
                totalBytes += cost
                moveToHead(existing)
            } else {
                let node = Node(key: key, value: value, cost: cost)
                map[key] = node
                totalBytes += cost
                insertAtHead(node)
            }
            evictIfNeeded()
        }

        func clear() {
            map.removeAll(keepingCapacity: false)
            head = nil
            tail = nil
            totalBytes = 0
        }

        private func insertAtHead(_ node: Node) {
            node.prev = nil
            node.next = head
            head?.prev = node
            head = node
            if tail == nil { tail = node }
        }

        private func moveToHead(_ node: Node) {
            guard head !== node else { return }
            let prev = node.prev
            let next = node.next
            prev?.next = next
            next?.prev = prev
            if tail === node { tail = prev }
            insertAtHead(node)
        }

        private func evictIfNeeded() {
            while map.count > maxEntries || totalBytes > maxBytes, let oldest = tail {
                map.removeValue(forKey: oldest.key)
                totalBytes -= oldest.cost
                let prev = oldest.prev
                prev?.next = nil
                oldest.prev = nil
                tail = prev
                if head === oldest { head = nil }
            }
        }
    }

    private static let sharedCache = SharedLRUCache()
    private static var availabilityCache: [String: (status: Int, fast: Bool, expires: TimeInterval)] = [:]
    private static var sharedSessions: [String: AnyObject] = [:]
    private static var memoryPressureSource: DispatchSourceMemoryPressure?
    private static var historyWatchers: [ObjectIdentifier: AnyCancellable] = [:]
    private static var historySnapshots: [ObjectIdentifier: [String]] = [:]

    static var sharedCacheCount: Int { sharedCache.count }

    static func clearSharedCache() {
        sharedCache.clear()
        availabilityCache.removeAll()
        sharedSessions.removeAll()
    }

    private static func installCacheInvalidators() {
        if memoryPressureSource == nil {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { PageTranslator.clearSharedCache() }
            }
            source.resume()
            memoryPressureSource = source
        }
        for profile in Profiles.shared.list {
            for history in Spaces.histories(of: profile.id) {
                let id = ObjectIdentifier(history)
                guard historyWatchers[id] == nil else { continue }
                historySnapshots[id] = history.recent().map(\.key)
                historyWatchers[id] = history.objectWillChange.sink { [weak history] _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let history else { return }
                            let before = PageTranslator.historySnapshots[id] ?? []
                            let now = history.recent().map(\.key)
                            PageTranslator.historySnapshots[id] = now
                            if (!before.isEmpty && now.isEmpty) || now.count < before.count {
                                PageTranslator.clearSharedCache()
                            } else if !before.isEmpty {
                                let nowSet = Set(now)
                                if before.contains(where: { !nowSet.contains($0) }) && now.count <= before.count {
                                    PageTranslator.clearSharedCache()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private weak var tab: Tab?
    private weak var web: WKWebView?
    let target: Locale.Language
    private let predetected: Locale.Language?
    private let useSharedCache: Bool
    private(set) var source: Locale.Language?
    private var task: Task<Void, Never>?
    private var activeApplies: [Task<Int, Error>] = []
    private var jobs: AsyncStream<WKFrameInfo?>.Continuation?
    private var frames: [WKFrameInfo] = []
    private var sessions: [String: Translate?] = [:]
    private var leases: [AnyObject] = []
    private var cache: [String: String] = [:]
    private(set) var report: [String: Any] = [:]
    private var done: (([String: Any]) -> Void)?

    private init(tab: Tab, target: Locale.Language, from predetected: Locale.Language? = nil) {
        self.tab = tab
        self.web = tab.built
        self.target = target
        self.predetected = predetected
        let isPrivate = tab.shy || tab.built.map { !$0.configuration.websiteDataStore.isPersistent } == true
        self.useSharedCache = !isPrivate
        if !isPrivate {
            PageTranslator.installCacheInvalidators()
        }
    }

    @discardableResult
    static func start(_ tab: Tab, to requested: Locale.Language? = nil, from predetected: Locale.Language? = nil,
                      done: (([String: Any]) -> Void)? = nil) -> PageTranslator? {
        let target = requested ?? preferredTarget
        tab.translator?.end(restore: true)
        guard enabled, tab.built != nil else {
            done?(["error": enabled ? "no page" : "off"])
            return nil
        }
        let translator = PageTranslator(tab: tab, target: target, from: predetected)
        translator.done = done
        tab.translator = translator
        tab.translation = TranslationMark(from: predetected.map(code), to: code(target), phase: .working)
        let (stream, continuation) = AsyncStream<WKFrameInfo?>.makeStream()
        translator.jobs = continuation
        translator.task = Task { @MainActor in
            await translator.run(stream)
        }
        return translator
    }

    func end(restore: Bool) {
        task?.cancel()
        let pendingApplies = activeApplies
        activeApplies.removeAll()
        for applyTask in pendingApplies { applyTask.cancel() }
        jobs?.finish()
        jobs = nil
        for lease in leases { (lease as? Closable)?.close() }
        leases = []
        if let tab, tab.translator === self {
            tab.translator = nil
            if tab.translation?.failed != true { tab.translation = nil }
        }
        if restore, let web {
            let frames = self.frames
            Task { @MainActor in
                for applyTask in pendingApplies { _ = try? await applyTask.value }
                for frame in [nil] + frames.map(Optional.some) {
                    _ = try? await web.callAsyncJavaScript(PageTranslator.restoreCall, in: frame, contentWorld: Web.world)
                }
            }
        }
        finish()
    }

    /// The page, or one of its frames, changed its words.
    func changed(in frame: WKFrameInfo?) { jobs?.yield(frame) }

    /// A frame that loaded while the page is translated, or after.
    func arrived(_ frame: WKFrameInfo) { jobs?.yield(frame) }

    private func finish() {
        if let done {
            self.done = nil
            done(report)
        }
    }

    // MARK: - the run

    private func run(_ stream: AsyncStream<WKFrameInfo?>) async {
        guard let web, let tab else { return }
        let start = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
        report = ["target": PageTranslator.code(target), "units": 0, "parts": 0, "requests": 0, "sent": 0,
                  "cached": 0, "applied": 0, "kept": 0, "chars": 0, "frames": 0, "rounds": 0, "languages": [String: Int]()]
        do {
            let first: [Unit]
            let from: Locale.Language
            if let predetected {
                first = try await collect(nil, injecting: true)
                report["collectMs"] = ms()
                from = predetected
            } else {
                let (hint, collected) = try await collectWithLang(nil, injecting: true)
                first = collected
                report["collectMs"] = ms()
                let sample = String(first.prefix(400).map(\.plain).joined(separator: "\n").prefix(4000))
                guard let detected = PageTranslator.detect(sample, hint: hint) else {
                    throw Failure("Search couldn't tell which language this page is in", issue: .unidentified)
                }
                from = detected
            }
            try Task.checkCancellation()
            source = from
            report["source"] = PageTranslator.code(from)
            tab.translation = TranslationMark(from: PageTranslator.code(from), to: PageTranslator.code(target), phase: .working)
            if !PageTranslator.same(from, target) {
                sessions[PageTranslator.code(from)] = try await session(from: from, main: true)
            }
            try await process(first, in: nil) { self.report["firstSliceMs"] = self.report["firstSliceMs"] ?? ms() }
            let initialFrames = tab.translateFrames
            if initialFrames.count <= 1 {
                for frame in initialFrames {
                    try await frameRound(frame)
                }
            } else {
                let maxConcurrent = 3
                var idx = 0
                try await withThrowingTaskGroup(of: Void.self) { group in
                    while idx < min(maxConcurrent, initialFrames.count) {
                        let frame = initialFrames[idx]
                        idx += 1
                        group.addTask { @MainActor in
                            try await self.frameRound(frame)
                        }
                    }
                    while try await group.next() != nil {
                        if idx < initialFrames.count {
                            let frame = initialFrames[idx]
                            idx += 1
                            group.addTask { @MainActor in
                                try await self.frameRound(frame)
                            }
                        }
                    }
                }
            }
            try Task.checkCancellation()
            report["fullMs"] = ms()
            if (report["applied"] as? Int ?? 0) == 0, PageTranslator.same(from, target) {
                throw Failure("This page is already in \(PageTranslator.name(PageTranslator.code(target)))", issue: .already(PageTranslator.code(target)))
            }
            tab.translation?.phase = .done
            finish()
            for await frame in stream {
                if Task.isCancelled { break }
                if let frame { try await frameRound(frame) } else { try await process(collect(nil), in: nil) }
                report["rounds"] = (report["rounds"] as? Int ?? 0) + 1
            }
        } catch is CancellationError {
        } catch {
            guard tab.translator === self, !Task.isCancelled else { return }
            let failure = (error as? Failure) ?? PageTranslator.describe(error, from: source, to: target)
            report["error"] = failure.message
            report["errorDetail"] = "\(error)"
            tab.failTranslation(TranslationMark(from: source.map(PageTranslator.code), to: PageTranslator.code(target), phase: .failed(failure.message), issue: failure.issue))
            end(restore: true)
        }
    }

    private func frameRound(_ frame: WKFrameInfo) async throws {
        let alreadyInjected = frames.contains(where: { $0 === frame })
        let units: [Unit]
        do {
            if alreadyInjected {
                if let existing = try await collectIfPresent(frame) {
                    units = existing
                } else {
                    units = try await collect(frame, injecting: true)
                }
            } else {
                units = try await collect(frame, injecting: true)
            }
        } catch {
            tab?.translateFrames.removeAll { $0 === frame }
            return
        }
        if !alreadyInjected {
            frames.append(frame)
            report["frames"] = frames.count
        }
        try await process(units, in: frame)
    }

    // MARK: - the page's words

    /// A run of a block's inline text, or one attribute: what the page
    /// script hands over. `parts` go back each to its own node; `fixed`
    /// ones (code, a number, a notranslate name) are only there so the
    /// sentence reads whole, and are never written.
    struct Unit {
        let id: Int
        let parts: [String]
        let gaps: [Bool]
        let fixed: [Bool]
        let plain: String

        init(id: Int, parts: [String], gaps: [Bool], fixed: [Bool]) {
            self.id = id
            self.parts = parts
            self.gaps = gaps
            self.fixed = fixed
            if parts.count == 1 {
                self.plain = parts[0]
            } else {
                var total = 0
                for (index, part) in parts.enumerated() {
                    total += part.utf8.count + (index > 0 && gaps[index] ? 1 : 0)
                }
                var out = ""
                out.reserveCapacity(total)
                for (index, part) in parts.enumerated() {
                    if index > 0 && gaps[index] { out.append(" ") }
                    out.append(part)
                }
                self.plain = out
            }
        }
    }

    private static func parseUnits(_ raw: [Any]) -> [Unit] {
        raw.compactMap { item in
            guard let row = item as? [Any], row.count == 4, let id = (row[0] as? NSNumber)?.intValue,
                  let parts = row[1] as? [String], let gaps = row[2] as? [Any], let fixed = row[3] as? [Any],
                  gaps.count == parts.count, fixed.count == parts.count, !parts.isEmpty else { return nil }
            return Unit(id: id, parts: parts, gaps: gaps.map { ($0 as? NSNumber)?.boolValue ?? false },
                        fixed: fixed.map { ($0 as? NSNumber)?.boolValue ?? false })
        }
    }

    private func collect(_ frame: WKFrameInfo?, injecting: Bool = false) async throws -> [Unit] {
        guard let web else { return [] }
        let call = (injecting ? PageTranslator.script + ";\n" : "") + "return window.__searchTr ? __searchTr.collect() : []"
        let raw = try await web.callAsyncJavaScript(call, in: frame, contentWorld: Web.world) as? [Any] ?? []
        return Self.parseUnits(raw)
    }

    private func collectIfPresent(_ frame: WKFrameInfo?) async throws -> [Unit]? {
        guard let web else { return [] }
        let raw = try await web.callAsyncJavaScript("return window.__searchTr ? __searchTr.collect() : null",
                                                    in: frame, contentWorld: Web.world)
        guard let array = raw as? [Any] else { return nil }
        return Self.parseUnits(array)
    }

    private func collectWithLang(_ frame: WKFrameInfo?, injecting: Bool) async throws -> (String?, [Unit]) {
        guard let web else { return (nil, []) }
        let call = (injecting ? PageTranslator.script + ";\n" : "") + "return [document.documentElement.lang || '', window.__searchTr ? __searchTr.collect() : []]"
        let raw = try await web.callAsyncJavaScript(call, in: frame, contentWorld: Web.world) as? [Any]
        let hint = raw?.first as? String
        let list = (raw?.count ?? 0) >= 2 ? (raw?[1] as? [Any] ?? []) : []
        return (hint, Self.parseUnits(list))
    }

    private func process(_ units: [Unit], in frame: WKFrameInfo?, first: (() -> Void)? = nil) async throws {
        guard !units.isEmpty, let web else { return }
        report["units"] = (report["units"] as? Int ?? 0) + units.count
        report["parts"] = (report["parts"] as? Int ?? 0) + units.reduce(0) { $0 + $1.parts.count }
        report["chars"] = (report["chars"] as? Int ?? 0) + units.reduce(0) { $0 + $1.plain.count }
        var index = 0
        var size = 24
        var isFirstSlice = true
        var pendingApply: Task<Int, Error>?
        defer { pendingApply?.cancel() }
        while index < units.count {
            try Task.checkCancellation()
            var slice: [Unit] = []
            var chars = 0
            while index < units.count, slice.count < size, chars < (size > 24 ? 12000 : 3000) {
                slice.append(units[index]); chars += units[index].plain.count; index += 1
            }
            size = 160
            let page = source.map(PageTranslator.code) ?? PageTranslator.code(target)
            let texts = slice.map(\.plain)
            let languages = await Task.detached(priority: .userInitiated) {
                PageTranslator.languages(of: texts, page: page)
            }.value
            try Task.checkCancellation()
            var out: [Int: [String]?] = [:]
            var counts = report["languages"] as? [String: Int] ?? [:]
            let uniqueLanguages = Array(Set(languages))
            if uniqueLanguages.count <= 1 {
                for language in uniqueLanguages {
                    let group = slice.indices.filter { languages[$0] == language }.map { slice[$0] }
                    counts[language, default: 0] += group.count
                    guard let translate = try await translator(for: language) else {
                        for unit in group { out[unit.id] = .some(nil) }
                        report["kept"] = (report["kept"] as? Int ?? 0) + group.count
                        continue
                    }
                    let done = try await translateUnits(group, language: language, with: translate)
                    for (unit, parts) in zip(group, done) { out[unit.id] = .some(parts) }
                }
            } else {
                var readyGroups: [(language: String, group: [Unit], translate: Translate)] = []
                for language in uniqueLanguages {
                    let group = slice.indices.filter { languages[$0] == language }.map { slice[$0] }
                    counts[language, default: 0] += group.count
                    guard let translate = try await translator(for: language) else {
                        for unit in group { out[unit.id] = .some(nil) }
                        report["kept"] = (report["kept"] as? Int ?? 0) + group.count
                        continue
                    }
                    readyGroups.append((language, group, translate))
                }
                let translatedGroups: [([Unit], [[String]])] = try await withThrowingTaskGroup(of: ([Unit], [[String]]).self) { group in
                    for item in readyGroups {
                        group.addTask { @MainActor in
                            let done = try await self.translateUnits(item.group, language: item.language, with: item.translate)
                            return (item.group, done)
                        }
                    }
                    var results: [([Unit], [[String]])] = []
                    for try await pair in group { results.append(pair) }
                    return results
                }
                for (groupUnits, done) in translatedGroups {
                    for (unit, parts) in zip(groupUnits, done) { out[unit.id] = .some(parts) }
                }
            }
            report["languages"] = counts
            let pairs: [[Any]] = slice.map { unit in
                [NSNumber(value: unit.id), (out[unit.id] ?? nil).map { $0 as Any } ?? NSNull()]
            }
            if let prior = pendingApply {
                pendingApply = nil
                let priorCount = try await prior.value
                report["applied"] = (report["applied"] as? Int ?? 0) + priorCount
            }
            try Task.checkCancellation()
            if isFirstSlice || index >= units.count {
                let applied = try await web.callAsyncJavaScript("return window.__searchTr ? __searchTr.apply(pairs) : 0",
                                                                arguments: ["pairs": pairs], in: frame, contentWorld: Web.world)
                report["applied"] = (report["applied"] as? Int ?? 0) + ((applied as? NSNumber)?.intValue ?? 0)
                if isFirstSlice {
                    isFirstSlice = false
                    first?()
                }
            } else {
                let applyTask = Task<Int, Error> { @MainActor in
                    try Task.checkCancellation()
                    let applied = try await web.callAsyncJavaScript("return window.__searchTr ? __searchTr.apply(pairs) : 0",
                                                                    arguments: ["pairs": pairs], in: frame, contentWorld: Web.world)
                    return (applied as? NSNumber)?.intValue ?? 0
                }
                pendingApply = applyTask
                activeApplies.append(applyTask)
            }
        }
        if let prior = pendingApply {
            pendingApply = nil
            let priorCount = try await prior.value
            report["applied"] = (report["applied"] as? Int ?? 0) + priorCount
        }
    }

    /// The session for a source language: nil for the reader's own and for
    /// one this Mac can't do. A language other than the page's own is only
    /// used when it is already on the Mac: no download sheet for a quote.
    private func translator(for code: String) async throws -> Translate? {
        let language = Locale.Language(identifier: code)
        if PageTranslator.same(language, target) { return nil }
        if let known = sessions[code] { return known }
        let made = try? await session(from: language, main: false)
        sessions[code] = .some(made)
        return made
    }

    /// Translates each unit: a run of several parts as one sentence with
    /// marks between its parts, put back in pieces; one whose marks don't
    /// come back intact, part by part.
    private func translateUnits(_ units: [Unit], language: String, with translate: Translate) async throws -> [[String]] {
        var wanted: [String] = []
        var joined: [Int: String] = [:]
        for (index, unit) in units.enumerated() {
            if unit.parts.count > 1, let line = PageTranslator.joined(unit.parts, gaps: unit.gaps) {
                joined[index] = line
                wanted.append(line)
            } else {
                for (part, fixed) in zip(unit.parts, unit.fixed) where !fixed { wanted.append(part) }
            }
        }
        var got = try await strings(wanted, language: language, with: translate)
        var results: [[String]?] = Array(repeating: nil, count: units.count)
        var again: [Int] = []
        for (index, unit) in units.enumerated() {
            if let line = joined[index] {
                if let back = got[line], let pieces = PageTranslator.split(back, count: unit.parts.count),
                   zip(pieces, zip(unit.parts, unit.fixed)).allSatisfy({ piece, part in part.1 || !PageTranslator.letters(part.0) || !piece.isEmpty }) {
                    results[index] = pieces
                } else {
                    again.append(index)
                }
            }
        }
        // Marks lost: the pieces one by one, still once each.
        if !again.isEmpty {
            report["unjoined"] = (report["unjoined"] as? Int ?? 0) + again.count
            let pieces = again.flatMap { index in zip(units[index].parts, units[index].fixed).filter { !$0.1 }.map(\.0) }
            got.merge(try await strings(pieces, language: language, with: translate)) { $1 }
        }
        for (index, unit) in units.enumerated() where results[index] == nil {
            results[index] = zip(unit.parts, unit.fixed).map { part, fixed in fixed ? part : (got[part] ?? part) }
        }
        return results.map { $0 ?? [] }
    }

    private func strings(_ texts: [String], language: String, with translate: Translate) async throws -> [String: String] {
        var out: [String: String] = [:]
        var missing: [String] = []
        var seen = Set<String>()
        let targetCode = PageTranslator.code(target)
        let localPrefix = language + "\u{1}"
        let sharedPrefix = language + "\u{1}" + targetCode + "\u{1}"
        for text in texts {
            let localKey = localPrefix + text
            if let known = cache[localKey] {
                out[text] = known
                report["cached"] = (report["cached"] as? Int ?? 0) + 1
            } else if useSharedCache, let shared = PageTranslator.sharedCache.get(sharedPrefix + text) {
                cache[localKey] = shared
                out[text] = shared
                report["cached"] = (report["cached"] as? Int ?? 0) + 1
            } else if seen.insert(text).inserted {
                missing.append(text)
            } else {
                report["cached"] = (report["cached"] as? Int ?? 0) + 1
            }
        }
        guard !missing.isEmpty else { return out }
        report["requests"] = (report["requests"] as? Int ?? 0) + 1
        report["sent"] = (report["sent"] as? Int ?? 0) + missing.count
        let back = try await translate(missing)
        for (text, translated) in zip(missing, back) {
            cache[localPrefix + text] = translated
            if useSharedCache {
                PageTranslator.sharedCache.set(translated, for: sharedPrefix + text)
            }
            out[text] = translated
        }
        return out
    }

    // MARK: - marks between a sentence's parts

    nonisolated static func mark(_ index: Int) -> String { "[\(index)]" }
    nonisolated private static let marks = try! NSRegularExpression(pattern: #"\[\d+\]"#)

    nonisolated static func letters(_ text: String) -> Bool {
        text.unicodeScalars.contains { CharacterSet.letters.contains($0) }
    }

    /// The parts as one sentence, a mark before each but the first; nil when
    /// the text has something that looks like a mark already.
    nonisolated static func joined(_ parts: [String], gaps: [Bool]) -> String? {
        var out = ""
        for (index, part) in parts.enumerated() {
            let range = NSRange(part.startIndex..., in: part)
            if marks.firstMatch(in: part, range: range) != nil { return nil }
            if index > 0 { out += (gaps[index] ? " " : "") + mark(index) }
            out += part
        }
        return out
    }

    nonisolated static func split(_ text: String, count: Int) -> [String]? {
        let range = NSRange(location: 0, length: text.utf16.count)
        let found = marks.matches(in: text, range: range)
        guard found.count == count - 1 else { return nil }
        var pieces: [String] = []
        pieces.reserveCapacity(count)
        var cursor = text.startIndex
        for (offset, match) in found.enumerated() {
            guard let matchRange = Range(match.range, in: text),
                  text[matchRange] == mark(offset + 1) else { return nil }
            pieces.append(String(text[cursor..<matchRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines))
            cursor = matchRange.upperBound
        }
        pieces.append(String(text[cursor...]).trimmingCharacters(in: .whitespacesAndNewlines))
        return pieces
    }

    // MARK: - which language

    /// The page's language, from its words; the page's own lang attribute
    /// when the words don't say clearly.
    nonisolated static func detect(_ text: String, hint: String?) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let best = recognizer.languageHypotheses(withMaximum: 1).first
        if let best, best.key != .undetermined, best.value >= 0.5 || hint?.isEmpty != false {
            return Locale.Language(identifier: best.key.rawValue)
        }
        if let hint, !hint.isEmpty { return Locale.Language(identifier: hint) }
        return nil
    }

    /// Each block's own language where it is long enough to tell and says
    /// so clearly; the page's otherwise.
    nonisolated static func languages(of texts: [String], page: String) -> [String] {
        let recognizer = NLLanguageRecognizer()
        return texts.map { text in
            guard text.count >= 40 else { return page }
            recognizer.reset()
            recognizer.processString(text)
            guard let best = recognizer.languageHypotheses(withMaximum: 1).first,
                  best.key != .undetermined, best.value >= 0.8 else { return page }
            return code(Locale.Language(identifier: best.key.rawValue))
        }
    }

    // MARK: - the translator

    typealias Translate = ([String]) async throws -> [String]

    private func session(from: Locale.Language, main: Bool) async throws -> Translate? {
        if PageTranslator.fake {
            let tag = "[\(PageTranslator.code(from))→\(PageTranslator.code(target))] "
            return { strings in strings.map { tag + $0 } }
        }
        guard #available(macOS 15, *) else { throw Failure("Translate Page needs macOS 15 or later", issue: .needsMac15) }
        let pairKey = PageTranslator.code(from) + "\u{1}" + PageTranslator.code(target)
        let now = ProcessInfo.processInfo.systemUptime
        var fast = false
        let status: LanguageAvailability.Status
        if useSharedCache, let cached = PageTranslator.availabilityCache[pairKey], now < cached.expires {
            fast = cached.fast
            switch cached.status {
            case 0: status = .unsupported
            case 1: status = .installed
            default: status = .supported
            }
        } else {
            #if compiler(>=6.3)
            if #available(macOS 26.4, *) {
                let quick = await LanguageAvailability(preferredStrategy: .lowLatency).status(from: from, to: target)
                fast = quick != .unsupported
                status = fast ? quick : await LanguageAvailability(preferredStrategy: .highFidelity).status(from: from, to: target)
            } else {
                status = await LanguageAvailability().status(from: from, to: target)
            }
            #else
            status = await LanguageAvailability().status(from: from, to: target)
            #endif
            if useSharedCache {
                let rawStatus = status == .unsupported ? 0 : status == .installed ? 1 : 2
                PageTranslator.availabilityCache[pairKey] = (rawStatus, fast, now + 60)
            }
        }
        try Task.checkCancellation()
        if main { report["availability"] = "\(status)" }
        switch status {
        case .unsupported:
            if main {
                throw Failure("\(PageTranslator.name(PageTranslator.code(from))) to \(PageTranslator.name(PageTranslator.code(target))) can't be translated on this Mac", issue: .unsupported(PageTranslator.code(from), PageTranslator.code(target)))
            }
            return nil
        case .installed:
            let sessionKey = pairKey + (fast ? ":fast" : ":std")
            #if compiler(>=6.3)
            if #available(macOS 26.4, *) {
                let session: TranslationSession
                if useSharedCache, let cached = PageTranslator.sharedSessions[sessionKey] as? TranslationSession {
                    session = cached
                } else {
                    session = TranslationSession(installedSource: from, target: target,
                                                 preferredStrategy: fast ? .lowLatency : .highFidelity)
                    if useSharedCache { PageTranslator.sharedSessions[sessionKey] = session }
                }
                return { strings in
                    do {
                        return try await PageTranslator.translate(strings, with: session)
                    } catch {
                        if error is TranslationError {
                            PageTranslator.availabilityCache.removeValue(forKey: pairKey)
                            PageTranslator.sharedSessions.removeValue(forKey: sessionKey)
                        }
                        throw error
                    }
                }
            }
            #endif
            if #available(macOS 26, *) {
                let session: TranslationSession
                if useSharedCache, let cached = PageTranslator.sharedSessions[sessionKey] as? TranslationSession {
                    session = cached
                } else {
                    session = TranslationSession(installedSource: from, target: target)
                    if useSharedCache { PageTranslator.sharedSessions[sessionKey] = session }
                }
                return { strings in
                    do {
                        return try await PageTranslator.translate(strings, with: session)
                    } catch {
                        if error is TranslationError {
                            PageTranslator.availabilityCache.removeValue(forKey: pairKey)
                            PageTranslator.sharedSessions.removeValue(forKey: sessionKey)
                        }
                        throw error
                    }
                }
            }
        default:
            if !main { return nil }
        }
        PageTranslator.availabilityCache.removeValue(forKey: pairKey)
        guard let content = web?.window?.contentView else { throw Failure("Translate Page needs the tab in a window", issue: .needsWindow) }
        let lease = try await SessionLease.open(from: from, to: target, fast: fast, in: content)
        guard !Task.isCancelled else {
            lease.close()
            throw CancellationError()
        }
        leases.append(lease)
        let session: TranslationSession = lease.session
        return { strings in try await PageTranslator.translate(strings, with: session) }
    }

    @available(macOS 15, *)
    private static func translate(_ strings: [String], with session: TranslationSession) async throws -> [String] {
        let requests = strings.enumerated().map { TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset)) }
        var out = strings
        for response in try await session.translations(from: requests) {
            if let index = response.clientIdentifier.flatMap(Int.init), out.indices.contains(index) { out[index] = response.targetText }
        }
        return out
    }

    /// What went wrong, said quietly in the sign's menu.
    private static func describe(_ error: Error, from: Locale.Language?, to: Locale.Language) -> Failure {
        let language = from.map { name(code($0)) } ?? "this page's language"
        if #available(macOS 15, *), let error = error as? TranslationError {
            switch error {
            case .unsupportedLanguagePairing, .unsupportedSourceLanguage, .unsupportedTargetLanguage:
                return Failure("\(language) to \(name(code(to))) can't be translated on this Mac", issue: .unsupported(from.map(code), code(to)))
            case .unableToIdentifyLanguage:
                return Failure("Search couldn't tell which language this page is in", issue: .unidentified)
            default:
                break
            }
        }
        return Failure("\(language) wasn't translated. The language may still need to be downloaded, in System Settings › General › Language & Region › Translation Languages", issue: .download(from.map(code)))
    }

    struct Failure: LocalizedError {
        let message: String
        let issue: TranslationMark.Issue?
        init(_ message: String, issue: TranslationMark.Issue? = nil) { self.message = message; self.issue = issue }
        var errorDescription: String? { message }
    }

    // MARK: - the page side

    static let restoreCall = "return window.__searchTr ? __searchTr.restore() : 0"

    /// The script each frame gets once, in Search's world. Only text node
    /// values and four attributes are ever written, and each original is
    /// kept beside it.
    static let script = #"""
    if (!window.__searchTr) (function () {
      // Left as they are, with everything in them.
      var SKIP = { script:1, style:1, noscript:1, textarea:1, input:1, select:1, option:1, code:1, pre:1,
                   kbd:1, samp:1, 'var':1, svg:1, math:1, canvas:1, template:1, iframe:1, frame:1,
                   object:1, embed:1, video:1, audio:1, head:1 };
      // Inline: a sentence goes on through them.
      var INLINE = { a:1, abbr:1, b:1, bdi:1, bdo:1, big:1, cite:1, data:1, del:1, dfn:1, em:1, font:1,
                     i:1, ins:1, label:1, mark:1, nobr:1, q:1, s:1, small:1, span:1, strike:1, strong:1,
                     sub:1, sup:1, time:1, tt:1, u:1, img:1, wbr:1, code:1, kbd:1, samp:1, 'var':1 };
      // Read as part of the sentence around them, never written.
      var FIXED = { code:1, kbd:1, samp:1, 'var':1 };
      var ATTRS = ['title', 'alt', 'placeholder', 'aria-label'];
      var LETTER = /\p{L}/u, SPACE = /\S/;
      var texts = new Map();      // text node -> { orig, ours, sent, kept }
      var attrs = new Map();      // element -> { name: the same }
      var units = [];             // id -> { targets }
      var watched = [], touched = [], whole = true;
      var applying = false, timer = 0;
      var run = null, out = null;

      function post(m) { try { webkit.messageHandlers.officeTranslate.postMessage(m); } catch (e) {} }
      function pending(rec, v) { return rec.ours !== v && rec.sent !== v && rec.kept !== v; }
      function closed(el) {
        if (el.getAttribute('translate') === 'no') return true;
        if (el.classList && el.classList.contains('notranslate')) return true;
        var c = el.getAttribute('contenteditable');
        return c !== null && c !== 'false';
      }
      function blockOf(n) {
        var el = n.parentNode;
        while (el && el.nodeType === 1 && INLINE[el.localName]) el = el.parentNode;
        return el;
      }
      function close() {
        if (run && run.targets.some(function (t) { return !t.fixed; })) {
          var id = units.length;
          units.push({ targets: run.targets });
          out.push({ id: id, parts: run.parts, gaps: run.gaps, fixed: run.targets.map(function (t) { return !!t.fixed; }), at: run.at });
        }
        run = null;
      }
      function part(text, target, at, block, lead) {
        if (run && (run.block !== block || run.parts.length >= 16 || run.chars + text.length > 1500)) close();
        if (!run) run = { block: block, parts: [], gaps: [], targets: [], chars: 0, space: false, at: at };
        run.gaps.push(run.parts.length > 0 && (run.space || lead));
        run.parts.push(text.trim());
        run.targets.push(target);
        run.chars += text.length;
        run.space = /\s$/.test(text);
      }
      function fixedPart(el) {
        var t = el.textContent;
        if (!SPACE.test(t)) { if (run) run.space = true; return; }
        part(t, { fixed: true }, el, blockOf(el), /^\s/.test(t));
      }
      function attributes(el) {
        var name = el.localName;
        for (var i = 0; i < ATTRS.length; i++) {
          var a = ATTRS[i];
          if (a === 'alt' && name !== 'img' && name !== 'area' && name !== 'input') continue;
          if (a === 'placeholder' && name !== 'input' && name !== 'textarea') continue;
          var v = el.getAttribute(a);
          if (!v || !LETTER.test(v)) continue;
          var map = attrs.get(el);
          if (!map) { map = {}; attrs.set(el, map); }
          var rec = map[a];
          if (rec && !pending(rec, v)) continue;
          if (!rec) { rec = map[a] = { orig: v }; } else if (rec.ours !== v) { rec.orig = v; rec.ours = null; }
          rec.kept = null; rec.sent = v;
          var id = units.length;
          units.push({ targets: [{ el: el, attr: a, rec: rec }] });
          out.push({ id: id, parts: [v.trim()], gaps: [false], fixed: [false], at: el });
        }
      }
      // An element as the walk meets it: what it says about the sentence
      // being read, and whether to go into it.
      function element(el) {
        var name = el.localName;
        if (name === 'br') { close(); return NodeFilter.FILTER_SKIP; }
        if (closed(el)) {
          if (INLINE[name]) fixedPart(el); else close();
          return NodeFilter.FILTER_REJECT;
        }
        if (el.hasAttribute('title') || el.hasAttribute('alt') || el.hasAttribute('placeholder') || el.hasAttribute('aria-label')) attributes(el);
        if (SKIP[name]) {
          if (FIXED[name]) fixedPart(el); else close();
          return NodeFilter.FILTER_REJECT;
        }
        if (el.shadowRoot) { close(); watch(el.shadowRoot); walk(el.shadowRoot); close(); }
        if (!INLINE[name]) close();
        return NodeFilter.FILTER_SKIP;
      }
      function text(n) {
        var v = n.nodeValue;
        if (!v || !SPACE.test(v)) { if (run) run.space = true; return; }
        var block = blockOf(n);
        if (!LETTER.test(v)) { part(v, { fixed: true }, n.parentNode, block, /^\s/.test(v)); return; }
        var rec = texts.get(n);
        if (rec && !pending(rec, v)) { close(); return; }
        if (!rec) { rec = { orig: v }; texts.set(n, rec); }
        else if (rec.ours !== v) { rec.orig = v; rec.ours = null; }
        rec.kept = null; rec.sent = v;
        part(v, { node: n, rec: rec }, n.parentNode, block, /^\s/.test(v));
      }
      function walk(root) {
        var doc = root.ownerDocument || root;
        var w = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, {
          acceptNode: function (n) { return n.nodeType === 1 ? element(n) : NodeFilter.FILTER_ACCEPT; }
        });
        for (var n = w.nextNode(); n; n = w.nextNode()) if (n.nodeType === 3) text(n);
        close();
      }
      // Whether something changed is somewhere the walk goes.
      function open(el) {
        for (var e = el; e; ) {
          if (e.nodeType === 11) { e = e.host; continue; }
          if (e.nodeType !== 1) { e = e.parentNode; continue; }
          if (SKIP[e.localName] || closed(e)) return false;
          e = e.parentNode;
        }
        return true;
      }
      function top(el) {
        if (!el || !el.getBoundingClientRect) return 1e9;
        var r = el.getBoundingClientRect();
        if (r.width === 0 && r.height === 0) return 1e8;
        return r.bottom < 0 ? 1e7 - r.bottom : r.top;
      }
      function changed(node) {
        if (!whole) touched.push(node);
        if (touched.length > 200) { whole = true; touched = []; }
        if (!timer) timer = setTimeout(function () { timer = 0; post({ dirty: 1 }); }, 300);
      }
      var observer = new MutationObserver(function (records) {
        if (applying) return;
        for (var i = 0; i < records.length; i++) {
          var r = records[i], t = r.target;
          if (r.type === 'characterData') {
            var k = texts.get(t);
            if (k && (k.ours === t.nodeValue || k.sent === t.nodeValue)) continue;
            changed(t.parentNode);
          } else if (r.type === 'attributes') {
            var m = attrs.get(t), rec = m && m[r.attributeName];
            if (rec && (rec.ours === t.getAttribute(r.attributeName) || rec.sent === t.getAttribute(r.attributeName))) continue;
            changed(t);
          } else {
            var real = false;
            for (var j = 0; j < r.addedNodes.length; j++) {
              var a = r.addedNodes[j];
              if (a.nodeType === 1 || (a.nodeType === 3 && LETTER.test(a.nodeValue))) { real = true; break; }
            }
            if (real) changed(t);
          }
        }
      });
      function watch(root) {
        if (watched.indexOf(root) >= 0) return;
        watched.push(root);
        observer.observe(root, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ATTRS });
      }
      window.__searchTr = {
        // Every unit not yet sent: [id, parts, gaps, fixed], on screen first.
        collect: function () {
          if (document.designMode === 'on') return [];
          out = [];
          watch(document);
          var title = window === window.top && document.querySelector('title');
          if (title && title.firstChild && title.firstChild.nodeType === 3 && LETTER.test(title.textContent)) {
            text(title.firstChild); close();
          }
          var roots = whole ? [document.body || document.documentElement] : touched;
          whole = false; touched = [];
          var seen = new Set();
          for (var i = 0; i < roots.length; i++) {
            var root = roots[i];
            if (!root || !root.isConnected) continue;
            var covered = false;
            for (var p = root; p; p = p.parentNode) {
              if (seen.has(p)) { covered = true; break; }
            }
            if (covered) continue;
            if (root.nodeType === 1 && root !== document.body && !open(root)) continue;
            seen.add(root);
            if (root.nodeType === 1 && root !== document.body && root !== document.documentElement) {
              if (element(root) !== NodeFilter.FILTER_SKIP) { close(); continue; }
            }
            walk(root);
          }
          if (texts.size > 20000) texts.forEach(function (rec, node) { if (!node.isConnected) texts.delete(node); });
          var list = out; out = null;
          var topCache = new Map();
          var tops = list.map(function (u) {
            var el = u.at && u.at.nodeType === 1 ? u.at : u.at && u.at.parentElement;
            if (!el) return top(el);
            var cached = topCache.get(el);
            if (cached !== undefined) return cached;
            var val = top(el);
            topCache.set(el, val);
            return val;
          });
          var order = list.map(function (u, i) { return i; }).sort(function (a, b) { return tops[a] - tops[b] || a - b; });
          return order.map(function (i) { var u = list[i]; return [u.id, u.parts, u.gaps, u.fixed]; });
        },
        // [id, parts or null]: each part back in its own node; null keeps
        // the unit as it is (already in your language, or can't be done).
        apply: function (pairs) {
          applying = true;
          var n = 0;
          for (var i = 0; i < pairs.length; i++) {
            var u = units[pairs[i][0]], parts = pairs[i][1];
            if (!u) continue;
            units[pairs[i][0]] = null;
            for (var j = 0; j < u.targets.length; j++) {
              var t = u.targets[j];
              if (t.fixed) continue;
              var cur = t.node ? t.node.nodeValue : t.el.getAttribute(t.attr);
              if (cur !== t.rec.sent) continue;          // changed meanwhile: the next round has it
              t.rec.sent = null;
              var p = parts && parts[j];
              if (p == null || !SPACE.test(p)) { t.rec.kept = cur; continue; }
              var o = t.rec.orig, v = o.match(/^\s*/)[0] + p.trim() + o.match(/\s*$/)[0];
              t.rec.ours = v;
              if (t.node) t.node.nodeValue = v; else t.el.setAttribute(t.attr, v);
              n++;
            }
          }
          observer.takeRecords();
          applying = false;
          return n;
        },
        // Show Original: each value back exactly as it was, where the page
        // hasn't put something else there since.
        restore: function () {
          observer.disconnect();
          clearTimeout(timer);
          var n = 0;
          texts.forEach(function (rec, node) { if (rec.ours != null && node.nodeValue === rec.ours) { node.nodeValue = rec.orig; n++; } });
          attrs.forEach(function (map, el) {
            for (var a in map) { var rec = map[a]; if (rec.ours != null && el.getAttribute(a) === rec.ours) { el.setAttribute(a, rec.orig); n++; } }
          });
          delete window.__searchTr;
          return n;
        }
      };
    })();
    """#

    /// For every frame but the top, while the switch is on: "I'm here", so
    /// a frame of another site can be given the script too. Nothing else.
    static let announce = """
    if (window !== window.top) try { webkit.messageHandlers.officeTranslate.postMessage({ frame: 1 }); } catch (e) {}
    """
}

// MARK: - the session's view, before macOS 26 or for a download

@MainActor
private protocol Closable: AnyObject { func close() }

/// A 1×1 clear view in the tab's window whose translationTask hands out a
/// session, and holds it open until closed.
@available(macOS 15, *)
@MainActor
private final class SessionLease: Closable {
    private(set) var session: TranslationSession!
    private var host: NSView?
    private var hold: CheckedContinuation<Void, Never>?
    private var closed = false

    static func open(from: Locale.Language, to: Locale.Language, fast: Bool, in content: NSView) async throws -> SessionLease {
        let lease = SessionLease()
        let configuration: TranslationSession.Configuration
        #if compiler(>=6.3)
        if #available(macOS 26.4, *) {
            configuration = .init(source: from, target: to, preferredStrategy: fast ? .lowLatency : .highFidelity)
        } else {
            configuration = .init(source: from, target: to)
        }
        #else
        configuration = .init(source: from, target: to)
        #endif
        let session: TranslationSession = await withCheckedContinuation { got in
            var given = false
            let view = NSHostingView(rootView: SessionHost(configuration: configuration) { session in
                guard !given else { return }
                given = true
                got.resume(returning: session)
                await withCheckedContinuation { (hold: CheckedContinuation<Void, Never>) in
                    if lease.closed { hold.resume() } else { lease.hold = hold }
                }
            })
            view.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            view.alphaValue = 0.01
            content.addSubview(view)
            lease.host = view
        }
        lease.session = session
        return lease
    }

    func close() {
        closed = true
        hold?.resume()
        hold = nil
        host?.removeFromSuperview()
        host = nil
    }
}

@available(macOS 15, *)
private struct SessionHost: View {
    let configuration: TranslationSession.Configuration
    let work: (TranslationSession) async -> Void

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .translationTask(configuration) { session in await work(session) }
    }
}

// MARK: - the frames and the page's changes

/// Frames saying they're there, and pages saying their words changed.
final class TranslateRelay: NSObject, WKScriptMessageHandler {
    static let name = "officeTranslate"
    weak var tab: Tab?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let said = message.body as? [String: Any] else { return }
        let frame = message.frameInfo
        MainActor.assumeIsolated {
            guard let tab, let web = tab.built, web === message.webView else { return }
            if said["frame"] != nil, !frame.isMainFrame {
                tab.translateFrames.append(frame)
                if tab.translateFrames.count > 64 { tab.translateFrames.removeFirst() }
                tab.translator?.arrived(frame)
            } else if said["dirty"] != nil {
                tab.translator?.changed(in: frame.isMainFrame ? nil : frame)
            }
        }
    }
}

// MARK: - the tab

extension Tab {
    /// Translate Page, or Show Original, as the page's menu and the sign do.
    func toggleTranslation() {
        if let translator, translation?.failed != true {
            translator.end(restore: true)
        } else {
            PageTranslator.start(self)
        }
    }

    /// The page went: nothing to put back. A tab going to sleep translated
    /// is translated again when it wakes on the same page.
    func translationGone(sleeping: Bool) {
        if sleeping, let translator, let url = pageAddress {
            translateOnWake = (url, PageTranslator.code(translator.target))
        }
        translator?.end(restore: false)
        translation = nil
        translateFrames = []
    }

    func failTranslation(_ mark: TranslationMark) {
        translation = mark
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if self?.translation == mark { self?.translation = nil }
        }
    }

    /// Whether the page's language is one translated as it opens: always
    /// (Settings), or in this private tab only.
    func alwaysTranslates(_ code: String) -> Bool {
        shy ? translateLanguages.contains(code) || Shared.prefs.translateAlways.contains(code)
            : Shared.prefs.translateAlways.contains(code)
    }

    /// Always Translate <language>, on or off. A private tab keeps it to
    /// itself, written nowhere.
    func setAlwaysTranslates(_ code: String, _ on: Bool) {
        if shy {
            if on { translateLanguages.insert(code) } else { translateLanguages.remove(code) }
        } else {
            if on { Shared.prefs.translateAlways.insert(code) } else { Shared.prefs.translateAlways.remove(code) }
        }
    }

    /// A page has come in: translated if it's in a language you always
    /// translate, or if it's the one this tab had translated as it slept.
    func translateIfWanted() {
        guard PageTranslator.enabled, translator == nil, let web = built, let url = pageAddress,
              ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "") else { return }
        if let wake = translateOnWake {
            translateOnWake = nil
            if wake.url == url {
                PageTranslator.start(self, to: Locale.Language(identifier: wake.to))
                return
            }
        }
        let wanted = shy ? Shared.prefs.translateAlways.union(translateLanguages) : Shared.prefs.translateAlways
        guard !wanted.isEmpty else { return }
        web.callAsyncJavaScript(
            """
            return [document.documentElement.lang || '', (function () {
              var body = document.body;
              if (!body) return '';
              var skip = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1 };
              var walk = document.createTreeWalker(body, NodeFilter.SHOW_TEXT, {
                acceptNode: function (n) {
                  var p = n.parentElement;
                  if (!p) return NodeFilter.FILTER_REJECT;
                  var tag = p.tagName;
                  if (skip[tag] || tag === 'style' || tag === 'script') return NodeFilter.FILTER_REJECT;
                  return NodeFilter.FILTER_ACCEPT;
                }
              });
              var out = '', node;
              while ((node = walk.nextNode()) && out.length < 3000) {
                var s = node.nodeValue;
                if (s) {
                  var t = s.trim();
                  if (t) out += (out ? ' ' : '') + t;
                }
              }
              return out.slice(0, 3000);
            })()]
            """,
            in: nil, in: Web.world
        ) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, self.translator == nil, self.built === web,
                      let pair = (try? result.get()) as? [String], pair.count == 2,
                      let language = PageTranslator.detect(pair[1], hint: pair[0]),
                      !PageTranslator.same(language, PageTranslator.preferredTarget),
                      wanted.contains(PageTranslator.code(language)) else { return }
                PageTranslator.start(self, from: language)
            }
        }
    }
}

// MARK: - the sign and its menu

/// The sign beside a tab's title while its page is translated: the size
/// of the other marks there, and gone with the page or Show Original.
struct TranslateSign: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var tab: Tab
    var colour: Color = Palette.muted
    /// Drawn open, for a picture of it (tests).
    var shown = false

    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        if let mark = tab.translation {
            let lit = hovering || showing || shown
            Button { showing.toggle() } label: {
                Image(systemName: mark.failed ? "exclamationmark.bubble" : "translate")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(lit ? Palette.ink : colour.opacity(mark.phase == .working ? 0.4 : 0.75))
                    .frame(width: 17, height: 15)
                    .background(Palette.ink.opacity(lit ? 0.07 : 0),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(TranslateMenu.heading(mark))
            .accessibilityLabel(TranslateMenu.heading(mark))
            .popover(isPresented: $showing, hangingFrom: .bottom) {
                TranslateMenu(tab: tab) { showing = false }
            }
            .animation(Motion.quick, value: hovering)
            .transition(.scale(scale: 0.5).combined(with: .opacity))
        }
    }
}

/// What the sign offers: Show Original, and Always Translate the page's
/// language (in a private tab, for that tab only).
struct TranslateMenu: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var tab: Tab
    @ObservedObject var prefs = Shared.prefs
    let done: () -> Void

    static func heading(_ mark: TranslationMark) -> String {
        let language = Language.shared
        let from = mark.from.map(PageTranslator.displayName)
        switch mark.phase {
        case .working:
            return from.map { language.format("translate.working_from", fallback: "Translating from %1$@…", $0) }
                ?? language.text("translate.working", fallback: "Translating…")
        case .done:
            return from.map { language.format("translate.done_from", fallback: "Translated from %1$@", $0) }
                ?? language.text("translate.done", fallback: "Translated")
        case .failed(let message):
            switch mark.issue {
            case .unidentified: return language.text("translate.error.unidentified", fallback: "Search couldn't tell which language this page is in")
            case .needsMac15: return language.text("translate.error.mac15", fallback: "Translate Page needs macOS 15 or later")
            case .needsWindow: return language.text("translate.error.window", fallback: "Translate Page needs the tab in a window")
            case .already(let code):
                return language.format("translate.error.already", fallback: "This page is already in %1$@", PageTranslator.displayName(code))
            case .unsupported(let source, let target):
                let sourceName = source.map(PageTranslator.displayName) ?? language.text("translate.this_language", fallback: "this page's language")
                return language.format("translate.error.unsupported", fallback: "%1$@ to %2$@ can't be translated on this Mac", sourceName, PageTranslator.displayName(target))
            case .download(let source):
                let sourceName = source.map(PageTranslator.displayName) ?? language.text("translate.this_language", fallback: "this page's language")
                return language.format("translate.error.download", fallback: "%1$@ wasn't translated. The language may still need to be downloaded, in System Settings › General › Language & Region › Translation Languages", sourceName)
            case nil: return message
            }
        }
    }

    var body: some View {
        let mark = tab.translation ?? TranslationMark(from: nil, to: "en", phase: .done)
        VStack(alignment: .leading, spacing: 0) {
            Text(TranslateMenu.heading(mark))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Palette.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.top, 11)
                .padding(.bottom, mark.failed ? 11 : 3)
            if !mark.failed {
                VStack(spacing: 1) {
                    Item(symbol: "arrow.uturn.backward", title: language.text("context.show_original", fallback: "Show Original")) {
                        tab.translator?.end(restore: true)
                        done()
                    }
                    if let from = mark.from {
                        let on = tab.alwaysTranslates(from)
                        Item(symbol: on ? "checkmark" : "circle.dashed",
                             title: tab.shy ? language.format("translate.in_tab", fallback: "Translate %1$@ in This Tab", PageTranslator.displayName(from)) : language.format("translate.always_menu", fallback: "Always Translate %1$@", PageTranslator.displayName(from))) {
                            tab.setAlwaysTranslates(from, !on)
                        }
                        .help(tab.shy ? language.text("translate.private_hint", fallback: "Only until this private tab closes") : language.text("translate.settings_hint", fallback: "Settings › Browsing › Pages lists the languages always translated"))
                    }
                }
                .padding(6)
                Divider().overlay(Palette.hairline)
                Text("ui.translated_on_this_mac_nothing_is_sent_anywhere", bundle: Language.resources)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.faint)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
            }
        }
        .frame(width: 270, alignment: .leading)
        .popoverGround()
    }

    private struct Item: View {
        let symbol: String
        let title: String
        let act: () -> Void
        @State private var hovering = false

        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Palette.muted).frame(width: 14)
                Text(title).font(.system(size: 12.5)).foregroundStyle(Palette.ink).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? Palette.wash : .clear))
            .contentShape(Rectangle())
            .onTapGesture(perform: act)
            .onHover { hovering = $0 }
        }
    }
}

/// Settings › General, under the switch: the languages translated as their
/// pages open, each with a way to stop.
struct TranslateLanguageList: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences

    var body: some View {
        ForEach(prefs.translateAlways.sorted(), id: \.self) { code in
            Rule()
            Line(language.format("translate.always", fallback: "Always translate %1$@", PageTranslator.displayName(code)),
                 language.format("translate.always_detail", fallback: "Pages in %1$@ are translated as they open", PageTranslator.displayName(code))) {
                Pill("ui.remove") { prefs.translateAlways.remove(code) }
            }
        }
    }
}

/// Load Apple's current language list only when this settings control appears.
struct TranslateTargetPicker: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences
    @State private var languages: [String] = []

    var body: some View {
        Picker(selection: $prefs.translateTarget) {
            Text("ui.system_default", bundle: Language.resources).tag("")
            if !prefs.translateTarget.isEmpty && !languages.contains(prefs.translateTarget) {
                Text(PageTranslator.displayName(prefs.translateTarget)).tag(prefs.translateTarget)
            }
            ForEach(languages, id: \.self) { code in
                Text(PageTranslator.displayName(code)).tag(code)
            }
        } label: { Text("ui.translation_language", bundle: Language.resources) }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .task {
            if #available(macOS 15, *) {
                let supported = await LanguageAvailability().supportedLanguages
                languages = Array(Set(supported.map(PageTranslator.code))).sorted {
                    PageTranslator.name($0).localizedStandardCompare(PageTranslator.name($1)) == .orderedAscending
                }
            }
        }
    }
}
