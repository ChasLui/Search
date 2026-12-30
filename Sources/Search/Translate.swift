import AppKit
import Combine
import NaturalLanguage
import SwiftUI
import Translation
import WebKit

// Immersive Page Translation (Translate.swift).
//
// Builds on Search's isolated Web.world architecture:
// - Default engine is Apple's on-device Translation framework (nothing leaves
//   this Mac). Users may optionally switch to local AI (Ollama, LM Studio) or
//   cloud AI / DeepL with their own Keychain-stored API key.
// - Default display mode is Immersive Bilingual: original text stays untouched
//   and styled translations appear cleanly beneath each readable block, with 7
//   adaptive light/dark themes, smart main-content filtering, inline code &
//   link preservation, layout protection, viewport-first lazy streaming, and
//   instant zero-cost switching between Bilingual and Translation Only.
// - Interactive features (Hover-to-Translate, Input Box Triple-Space
//   Translation, Selection Translation Popup, Video Bilingual Subtitles) run
//   passively in Web.world via TranslateRelay with zero DOM changes until used.
// - Private tabs never read or write shared caches or persistent site/language rules.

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
        case missingKey(String), invalidEndpoint, engineFailed(String)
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

    /// macOS 15 has Apple's on-device framework sessions; external/local AI engines work on macOS 14+.
    static var available: Bool {
        if #available(macOS 15, *) { return true }
        return false
    }
    static var enabled: Bool { available || Shared.prefs.translateEngine != .apple }

    static func supportedCodes() async -> [String] {
        guard #available(macOS 15, *) else { return [] }
        let supported = await LanguageAvailability().supportedLanguages
        return Set(supported.map(code)).sorted {
            name($0).localizedStandardCompare(name($1)) == .orderedAscending
        }
    }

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

    // MARK: - shared cache & open-tab live sync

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

        init(maxEntries: Int = 8192, maxBytes: Int = 4 << 20) {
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
    private static let active = NSHashTable<PageTranslator>.weakObjects()

    static var sharedCacheCount: Int { sharedCache.count }

    static func clearSharedCache() {
        sharedCache.clear()
        availabilityCache.removeAll()
        sharedSessions.removeAll()
    }

    /// Live-updates display mode, bilingual style, and scope on all open
    /// translated tabs without re-translating already translated text.
    static func syncOpenTabs() {
        let prefs = Shared.prefs
        for translator in active.allObjects {
            translator.applyLivePreferences(
                mode: prefs.translateDisplayMode,
                style: prefs.translateBilingualStyle,
                scope: prefs.translateScope
            )
        }
        syncInteractiveConfig()
    }

    /// Pushes updated hover/input/selection/subtitle settings into all frames of active web views.
    static func syncInteractiveConfig() {
        let opts = interactiveConfigDictionary()
        for browser in Browsers.all {
            for tab in browser.tabs {
                guard let web = tab.built else { continue }
                applyInteractiveConfig(opts, to: web, frames: [nil] + tab.translateFrames.map(Optional.some))
            }
        }
    }

    static func interactiveConfigDictionary(prefs: Preferences? = nil) -> [String: Any] {
        let prefs = prefs ?? Shared.prefs
        return [
            "hoverTrigger": prefs.translateHoverTrigger.rawValue,
            "style": prefs.translateBilingualStyle.rawValue,
            "inputEnabled": prefs.translateInputEnabled,
            "selectionButton": prefs.translateSelectionButton,
            "subtitlesEnabled": prefs.translateSubtitles,
        ]
    }

    /// Tiny per-frame bootstrap script injected right after `announce` so even
    /// newly loaded frames and pre-didFinish documents honour disabled switches.
    static func interactiveConfigScript(prefs: Preferences? = nil) -> String {
        let dict = interactiveConfigDictionary(prefs: prefs)
        let json = (try? JSONSerialization.data(withJSONObject: dict))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "if (window.__searchTrInteractive) __searchTrInteractive.configure(\(json));"
    }

    static func applyInteractiveConfig(_ dict: [String: Any]? = nil, to web: WKWebView, frames: [WKFrameInfo?] = [nil]) {
        let opts = dict ?? interactiveConfigDictionary()
        for frame in frames {
            web.callAsyncJavaScript(
                "if (window.__searchTrInteractive) __searchTrInteractive.configure(opts);",
                arguments: ["opts": opts],
                in: frame,
                in: Web.world
            ) { _ in }
        }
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

    // MARK: - instance state

    private weak var tab: Tab?
    private weak var web: WKWebView?
    let target: Locale.Language
    private(set) var options: TranslateOptions
    private let predetected: Locale.Language?
    private let useSharedCache: Bool
    private(set) var source: Locale.Language?
    private var pageTitle: String?
    private var task: Task<Void, Never>?
    private var activeApplies: [Task<Int, Error>] = []
    private var jobs: AsyncStream<WKFrameInfo?>.Continuation?
    private var frames: [WKFrameInfo] = []
    private var sessions: [String: Translate?] = [:]
    private var leases: [AnyObject] = []
    private var cache: [String: String] = [:]
    private(set) var report: [String: Any] = [:]
    private var done: (([String: Any]) -> Void)?

    private init(tab: Tab, target: Locale.Language, from predetected: Locale.Language? = nil, options: TranslateOptions) {
        self.tab = tab
        self.web = tab.built
        self.target = target
        self.predetected = predetected
        self.options = options
        let isPrivate = tab.shy || tab.built.map { !$0.configuration.websiteDataStore.isPersistent } == true
        self.useSharedCache = !isPrivate
        if !isPrivate {
            PageTranslator.installCacheInvalidators()
        }
        PageTranslator.active.add(self)
    }

    @discardableResult
    static func start(
        _ tab: Tab,
        to requested: Locale.Language? = nil,
        from predetected: Locale.Language? = nil,
        mode: TranslateDisplayMode? = nil,
        style: TranslateBilingualStyle? = nil,
        scope: TranslateScope? = nil,
        done: (([String: Any]) -> Void)? = nil
    ) -> PageTranslator? {
        let target = requested ?? preferredTarget
        var opts = TranslateOptions.current()
        if let mode { opts.mode = mode }
        if let style { opts.style = style }
        if let scope { opts.scope = scope }
        // Chain onto any prior restore task so the old instance's
        // `delete window.__searchTr` NEVER races with the new run's inject.
        let priorRestore = tab.translator?.end(restore: true)
        guard enabled || opts.engine != .apple, tab.built != nil else {
            done?(["error": enabled ? "no page" : "off"])
            return nil
        }
        let translator = PageTranslator(tab: tab, target: target, from: predetected, options: opts)
        translator.done = done
        tab.translator = translator
        tab.translationProgress = (0, 0)
        tab.translation = TranslationMark(from: predetected.map(code), to: code(target), phase: .working)
        let (stream, continuation) = AsyncStream<WKFrameInfo?>.makeStream()
        translator.jobs = continuation
        translator.task = Task { @MainActor in
            if let priorRestore { await priorRestore.value }
            guard !Task.isCancelled else { return }
            await translator.run(stream)
        }
        return translator
    }

    @discardableResult
    func end(restore: Bool) -> Task<Void, Never>? {
        PageTranslator.active.remove(self)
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
            tab.translationProgress = (0, 0)
            if tab.translation?.failed != true { tab.translation = nil }
        }
        var restoreTask: Task<Void, Never>?
        if restore, let web {
            let frames = self.frames
            restoreTask = Task { @MainActor in
                for applyTask in pendingApplies { _ = try? await applyTask.value }
                for frame in [nil] + frames.map(Optional.some) {
                    _ = try? await web.callAsyncJavaScript(PageTranslator.restoreCall, in: frame, contentWorld: Web.world)
                }
            }
        }
        finish()
        return restoreTask
    }

    /// Instantly updates display mode / visual theme / scope across the main
    /// document and all translated frames without re-translating cached text.
    func applyLivePreferences(mode: TranslateDisplayMode? = nil, style: TranslateBilingualStyle? = nil, scope: TranslateScope? = nil) {
        let oldMode = options.mode
        let oldStyle = options.style
        let oldScope = options.scope
        if let mode { options.mode = mode }
        if let style { options.style = style }
        if let scope { options.scope = scope }
        guard let web else { return }
        let allFrames: [WKFrameInfo?] = [nil] + frames.map(Optional.some)

        if options.style != oldStyle {
            let newStyle = options.style.rawValue
            for frame in allFrames {
                web.callAsyncJavaScript(
                    "if (window.__searchTr) __searchTr.setStyle(style);",
                    arguments: ["style": newStyle],
                    in: frame, in: Web.world
                ) { _ in }
            }
            report["style"] = newStyle
        }
        if options.mode != oldMode {
            let newMode = options.mode.rawValue
            for frame in allFrames {
                web.callAsyncJavaScript(
                    "if (window.__searchTr) __searchTr.setMode(mode);",
                    arguments: ["mode": newMode],
                    in: frame, in: Web.world
                ) { _ in }
            }
            report["mode"] = newMode
        }
        if options.scope != oldScope {
            let newScope = options.scope.rawValue
            report["scope"] = newScope
            if options.scope == .fullPage {
                // Switching smart -> fullPage collects previously skipped chrome.
                for frame in allFrames {
                    web.callAsyncJavaScript(
                        "if (window.__searchTr) __searchTr.setScope(scope);",
                        arguments: ["scope": newScope],
                        in: frame, in: Web.world
                    ) { [weak self] _ in
                        MainActor.assumeIsolated { self?.changed(in: frame) }
                    }
                }
            } else if let tab {
                // Switching fullPage -> smart restarts cleanly so chrome is restored.
                PageTranslator.start(tab, to: target, from: source, mode: options.mode, style: options.style, scope: options.scope)
            }
        }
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

    private func jsConfig() -> [String: Any] {
        [
            "mode": options.mode.rawValue,
            "style": options.style.rawValue,
            "scope": options.scope.rawValue,
            "targetLang": PageTranslator.code(target),
            "lazy": options.engine != .apple || !Store.testing,
        ]
    }

    private func run(_ stream: AsyncStream<WKFrameInfo?>) async {
        guard let web, let tab else { return }
        let start = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(start) * 1000) }
        pageTitle = web.title
        report = [
            "target": PageTranslator.code(target),
            "mode": options.mode.rawValue,
            "style": options.style.rawValue,
            "scope": options.scope.rawValue,
            "engine": options.engine.rawValue,
            "units": 0, "parts": 0, "requests": 0, "sent": 0,
            "cached": 0, "applied": 0, "kept": 0, "chars": 0, "frames": 0, "rounds": 0,
            "languages": [String: Int](),
        ]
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
            let failure = (error as? Failure) ?? PageTranslator.describe(error, from: source, to: target, engine: options.engine)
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
        let call = (injecting ? PageTranslator.script + ";\nif (window.__searchTr) __searchTr.configure(opts);\n" : "")
            + "return window.__searchTr ? __searchTr.collect() : []"
        let args: [String: Any] = injecting ? ["opts": jsConfig()] : [:]
        let raw = try await web.callAsyncJavaScript(call, arguments: args, in: frame, contentWorld: Web.world) as? [Any] ?? []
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
        let call = (injecting ? PageTranslator.script + ";\nif (window.__searchTr) __searchTr.configure(opts);\n" : "")
            + "return [document.documentElement.lang || '', window.__searchTr ? __searchTr.collect() : []]"
        let args: [String: Any] = injecting ? ["opts": jsConfig()] : [:]
        let raw = try await web.callAsyncJavaScript(call, arguments: args, in: frame, contentWorld: Web.world) as? [Any]
        let hint = raw?.first as? String
        let list = (raw?.count ?? 0) >= 2 ? (raw?[1] as? [Any] ?? []) : []
        return (hint, Self.parseUnits(list))
    }

    private func process(_ units: [Unit], in frame: WKFrameInfo?, first: (() -> Void)? = nil) async throws {
        guard !units.isEmpty, let web else { return }
        report["units"] = (report["units"] as? Int ?? 0) + units.count
        report["parts"] = (report["parts"] as? Int ?? 0) + units.reduce(0) { $0 + $1.parts.count }
        report["chars"] = (report["chars"] as? Int ?? 0) + units.reduce(0) { $0 + $1.plain.count }
        if let tab {
            tab.translationProgress = (tab.translationProgress.done, tab.translationProgress.total + units.count)
        }
        var index = 0
        var size = options.engine == .apple ? 24 : 14
        var isFirstSlice = true
        var pendingApply: Task<Int, Error>?
        defer { pendingApply?.cancel() }
        while index < units.count {
            try Task.checkCancellation()
            var slice: [Unit] = []
            var chars = 0
            let maxChars = options.engine == .apple ? (size > 24 ? 12000 : 3000) : 4500
            while index < units.count, slice.count < size, chars < maxChars {
                slice.append(units[index]); chars += units[index].plain.count; index += 1
            }
            size = options.engine == .apple ? 160 : 28
            if options.mode == .bilingual, !PageTranslator.fake, options.engine != .apple {
                let ids = slice.map { NSNumber(value: $0.id) }
                _ = try? await web.callAsyncJavaScript(
                    "if (window.__searchTr) __searchTr.markLoading(ids);",
                    arguments: ["ids": ids], in: frame, contentWorld: Web.world
                )
            }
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
            if let tab {
                tab.translationProgress = (tab.translationProgress.done + slice.count, tab.translationProgress.total)
            }
        }
        if let prior = pendingApply {
            pendingApply = nil
            let priorCount = try await prior.value
            report["applied"] = (report["applied"] as? Int ?? 0) + priorCount
        }
    }

    private func translator(for code: String) async throws -> Translate? {
        let language = Locale.Language(identifier: code)
        if PageTranslator.same(language, target) { return nil }
        if let known = sessions[code] { return known }
        let made = try? await session(from: language, main: false)
        sessions[code] = .some(made)
        return made
    }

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
        let enginePrefix = options.cacheKeyPrefix
        let localPrefix = language + "\u{1}"
        let sharedPrefix = enginePrefix + "\u{1}" + language + "\u{1}" + targetCode + "\u{1}"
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

    nonisolated static func detect(_ text: String, hint: String?) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        // Short CJK/Japanese/Korean/Cyrillic/Arabic/Thai text (e.g. "你好世界" typed
        // on an English page) should not fall back to the page's `lang="en"` hint.
        if let scriptCode = TranslateLanguageDetector.distinctScriptLanguage(text, recognizer: recognizer) {
            return Locale.Language(identifier: scriptCode)
        }
        recognizer.reset()
        recognizer.processString(text)
        let best = recognizer.languageHypotheses(withMaximum: 1).first
        if let best, best.key != .undetermined, best.value >= 0.5 || hint?.isEmpty != false {
            return Locale.Language(identifier: best.key.rawValue)
        }
        if let hint, !hint.isEmpty { return Locale.Language(identifier: hint) }
        return nil
    }

    nonisolated static func languages(of texts: [String], page: String) -> [String] {
        let recognizer = NLLanguageRecognizer()
        return texts.map { text in
            TranslateLanguageDetector.detectBlock(text, page: page, recognizer: recognizer)
        }
    }

    // MARK: - the translator backends

    typealias Translate = ([String]) async throws -> [String]

    private func session(from: Locale.Language, main: Bool) async throws -> Translate? {
        if PageTranslator.fake {
            let tag = "[\(PageTranslator.code(from))→\(PageTranslator.code(target))] "
            return { strings in strings.map { tag + $0 } }
        }
        if options.engine != .apple {
            let engine = options.engine
            let apiKey = TranslateKeys.key(for: engine)
            if engine.needsKey, (apiKey ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if main {
                    throw Failure(TranslateEngineError.missingKey(engine).localizedDescription, issue: .missingKey(engine.fallbackTitle))
                }
                return nil
            }
            guard TranslateClient.resolvedBaseURL(for: engine, customEndpoint: options.customEndpoint, apiKey: apiKey) != nil else {
                if main {
                    throw Failure(TranslateEngineError.invalidEndpoint.localizedDescription, issue: .invalidEndpoint)
                }
                return nil
            }
            let sourceCode = PageTranslator.code(from)
            let targetCode = PageTranslator.code(target)
            let opts = options
            let context = pageTitle
            return { strings in
                try await TranslateClient.shared.translate(
                    strings,
                    from: sourceCode,
                    to: targetCode,
                    options: opts,
                    apiKey: apiKey,
                    pageContext: context
                )
            }
        }
        return try await appleSession(from: from, to: target, main: main, useSharedCache: useSharedCache, web: web) { lease in
            self.leases.append(lease)
        }
    }

    private func appleSession(
        from: Locale.Language,
        to target: Locale.Language,
        main: Bool,
        useSharedCache: Bool,
        web: WKWebView?,
        keepLease: @escaping (AnyObject) -> Void
    ) async throws -> Translate? {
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
                if quick == .installed {
                    fast = true
                    status = quick
                } else {
                    let high = await LanguageAvailability(preferredStrategy: .highFidelity).status(from: from, to: target)
                    fast = quick != .unsupported && high != .installed
                    status = fast ? quick : high
                }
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
        keepLease(lease)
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

    // MARK: - Snippet translation (Hover, Input Box, Selection, Subtitles)

    /// Translates a single snippet cleanly using the shared cache and active
    /// engine (Apple on-device or configured AI/DeepL), returning `(translated, sourceCode, targetCode)`.
    static func translateSnippet(
        _ text: String,
        in tab: Tab,
        target requestedTarget: Locale.Language? = nil,
        hint: String? = nil,
        isInputBox: Bool = false,
        allowDownloadPrompt: Bool = true
    ) async throws -> (translated: String, from: String, to: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", "", "") }
        let options = TranslateOptions.current()
        let detected = detect(trimmed, hint: hint) ?? Locale.Language(identifier: "en")
        let targetLang: Locale.Language
        if let requestedTarget {
            targetLang = requestedTarget
        } else if isInputBox {
            targetLang = resolveInputTarget(detected: detected, pageHint: hint, configured: options.inputTarget)
        } else {
            targetLang = preferredTarget
        }
        let fromCode = code(detected)
        let toCode = code(targetLang)
        if same(detected, targetLang) {
            return (trimmed, fromCode, toCode)
        }
        let isPrivate = tab.shy || tab.built.map { !$0.configuration.websiteDataStore.isPersistent } == true
        let cacheKey = options.cacheKeyPrefix + "\u{1}" + fromCode + "\u{1}" + toCode + "\u{1}" + trimmed
        if !isPrivate, let cached = sharedCache.get(cacheKey) {
            return (cached, fromCode, toCode)
        }
        let translated: String
        if fake {
            translated = "[\(fromCode)→\(toCode)] " + trimmed
        } else if options.engine != .apple {
            let apiKey = TranslateKeys.key(for: options.engine)
            let out = try await TranslateClient.shared.translate(
                [trimmed],
                from: fromCode,
                to: toCode,
                options: options,
                apiKey: apiKey,
                pageContext: tab.built?.title
            )
            translated = out.first ?? trimmed
        } else {
            guard #available(macOS 15, *) else {
                throw Failure("Translate Page needs macOS 15 or later", issue: .needsMac15)
            }
            var ephemeralLease: Closable?
            defer { ephemeralLease?.close() }
            let pairKey = fromCode + "\u{1}" + toCode
            let now = ProcessInfo.processInfo.systemUptime
            var fast = false
            let status: LanguageAvailability.Status
            if !isPrivate, let cached = availabilityCache[pairKey], now < cached.expires {
                fast = cached.fast
                switch cached.status {
                case 0: status = .unsupported
                case 1: status = .installed
                default: status = .supported
                }
            } else {
                #if compiler(>=6.3)
                if #available(macOS 26.4, *) {
                    let quick = await LanguageAvailability(preferredStrategy: .lowLatency).status(from: detected, to: targetLang)
                    if quick == .installed {
                        fast = true
                        status = quick
                    } else {
                        let high = await LanguageAvailability(preferredStrategy: .highFidelity).status(from: detected, to: targetLang)
                        fast = quick != .unsupported && high != .installed
                        status = fast ? quick : high
                    }
                } else {
                    status = await LanguageAvailability().status(from: detected, to: targetLang)
                }
                #else
                status = await LanguageAvailability().status(from: detected, to: targetLang)
                #endif
                if !isPrivate {
                    let rawStatus = status == .unsupported ? 0 : status == .installed ? 1 : 2
                    availabilityCache[pairKey] = (rawStatus, fast, now + 60)
                }
            }
            guard status != .unsupported else {
                throw Failure("\(name(fromCode)) to \(name(toCode)) can't be translated on this Mac", issue: .unsupported(fromCode, toCode))
            }
            if status == .installed, #available(macOS 26, *) {
                let sessionKey = pairKey + (fast ? ":fast" : ":std")
                let session: TranslationSession
                if !isPrivate, let cached = sharedSessions[sessionKey] as? TranslationSession {
                    session = cached
                } else {
                    #if compiler(>=6.3)
                    if #available(macOS 26.4, *) {
                        session = TranslationSession(installedSource: detected, target: targetLang,
                                                     preferredStrategy: fast ? .lowLatency : .highFidelity)
                    } else {
                        session = TranslationSession(installedSource: detected, target: targetLang)
                    }
                    #else
                    session = TranslationSession(installedSource: detected, target: targetLang)
                    #endif
                    if !isPrivate { sharedSessions[sessionKey] = session }
                }
                do {
                    translated = try await translate([trimmed], with: session).first ?? trimmed
                } catch {
                    if error is TranslationError {
                        availabilityCache.removeValue(forKey: pairKey)
                        sharedSessions.removeValue(forKey: sessionKey)
                    }
                    throw error
                }
            } else {
                guard allowDownloadPrompt else {
                    return (trimmed, fromCode, toCode)
                }
                availabilityCache.removeValue(forKey: pairKey)
                guard let content = tab.built?.window?.contentView else {
                    throw Failure("Translate Page needs the tab in a window", issue: .needsWindow)
                }
                let lease = try await SessionLease.open(from: detected, to: targetLang, fast: fast, in: content)
                ephemeralLease = lease
                translated = try await translate([trimmed], with: lease.session).first ?? trimmed
            }
        }
        if !isPrivate {
            sharedCache.set(translated, for: cacheKey)
        }
        return (translated, fromCode, toCode)
    }

    /// Picks the natural target language for Input Box Triple-Space translation:
    /// explicit user choice if set; otherwise English when typing non-English,
    /// or the page's language when typing English on a foreign-language site.
    nonisolated static func resolveInputTarget(detected: Locale.Language, pageHint: String?, configured: String) -> Locale.Language {
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return Locale.Language(identifier: trimmed) }
        let english = Locale.Language(identifier: "en")
        if !same(detected, english) { return english }
        if let pageHint, !pageHint.isEmpty {
            let pageLang = Locale.Language(identifier: pageHint)
            if !same(pageLang, detected) { return pageLang }
        }
        return english
    }

    /// What went wrong, said quietly in the sign's menu.
    private static func describe(_ error: Error, from: Locale.Language?, to: Locale.Language, engine: TranslateEngine = .apple) -> Failure {
        if let engineError = error as? TranslateEngineError {
            switch engineError {
            case .missingKey(let eng):
                return Failure(engineError.localizedDescription, issue: .missingKey(eng.fallbackTitle))
            case .invalidEndpoint:
                return Failure(engineError.localizedDescription, issue: .invalidEndpoint)
            case .http(_, _), .unreadableResponse, .network(_):
                return Failure(engineError.localizedDescription, issue: .engineFailed(engineError.localizedDescription))
            }
        }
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
        if engine != .apple {
            let msg = error.localizedDescription
            return Failure(msg, issue: .engineFailed(msg))
        }
        return Failure("\(language) wasn't translated. The language may still need to be downloaded, in System Settings › General › Language & Region › Translation Languages", issue: .download(from.map(code)))
    }

    struct Failure: LocalizedError {
        let message: String
        let issue: TranslationMark.Issue?
        init(_ message: String, issue: TranslationMark.Issue? = nil) { self.message = message; self.issue = issue }
        var errorDescription: String? { message }
    }

    static let restoreCall = "return window.__searchTr ? __searchTr.restore() : 0"
}

// MARK: - the session's view, before macOS 26 or for a download

@MainActor
private protocol Closable: AnyObject { func close() }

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
        let session: TranslationSession = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { got in
                var resolved = false
                let timeout = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(45))
                    guard !resolved else { return }
                    resolved = true
                    lease.close()
                    got.resume(throwing: CancellationError())
                }
                lease.onCancel = {
                    guard !resolved else { return }
                    resolved = true
                    timeout.cancel()
                    got.resume(throwing: CancellationError())
                }
                let view = NSHostingView(rootView: SessionHost(configuration: configuration) { session in
                    guard !resolved else { return }
                    resolved = true
                    timeout.cancel()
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
        } onCancel: {
            Task { @MainActor in lease.close() }
        }
        lease.session = session
        return lease
    }

    private var onCancel: (() -> Void)?

    func close() {
        closed = true
        let cancel = onCancel
        onCancel = nil
        cancel?()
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

// MARK: - the frames, page changes, and interactive translation relay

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
                PageTranslator.applyInteractiveConfig(to: web, frames: [frame])
                tab.translator?.arrived(frame)
            } else if said["dirty"] != nil {
                tab.translator?.changed(in: frame.isMainFrame ? nil : frame)
            } else if said["copy"] != nil, let text = said["text"] as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            } else if said["hover"] != nil,
                      let reqId = (said["reqId"] as? NSNumber)?.intValue,
                      let text = said["text"] as? String {
                let hint = said["langHint"] as? String
                let token = said["token"] as? String ?? ""
                let targetFrame: WKFrameInfo? = frame.isMainFrame ? nil : frame
                let epoch = tab.translateEpoch
                let t = Task { @MainActor [weak tab, weak web] in
                    guard let tab, let web else { return }
                    do {
                        let res = try await PageTranslator.translateSnippet(text, in: tab, hint: hint)
                        guard !Task.isCancelled, tab.translateEpoch == epoch, tab.built === web else { return }
                        _ = try? await web.callAsyncJavaScript(
                            "if (window.__searchTrInteractive) __searchTrInteractive.applyHover(reqId, text, err, token);",
                            arguments: ["reqId": reqId, "text": res.translated, "err": "", "token": token],
                            in: targetFrame, contentWorld: Web.world
                        )
                    } catch {
                        guard !Task.isCancelled, tab.translateEpoch == epoch, tab.built === web else { return }
                        _ = try? await web.callAsyncJavaScript(
                            "if (window.__searchTrInteractive) __searchTrInteractive.applyHover(reqId, text, err, token);",
                            arguments: ["reqId": reqId, "text": "", "err": error.localizedDescription, "token": token],
                            in: targetFrame, contentWorld: Web.world
                        )
                    }
                }
                tab.trackInteractiveTranslateTask(t)
            } else if said["input"] != nil,
                      let reqId = (said["reqId"] as? NSNumber)?.intValue,
                      let text = said["text"] as? String {
                let pageLang = said["pageLang"] as? String
                let token = said["token"] as? String ?? ""
                let targetFrame: WKFrameInfo? = frame.isMainFrame ? nil : frame
                let epoch = tab.translateEpoch
                let t = Task { @MainActor [weak tab, weak web] in
                    guard let tab, let web else { return }
                    do {
                        let res = try await PageTranslator.translateSnippet(text, in: tab, hint: pageLang, isInputBox: true)
                        guard !Task.isCancelled, tab.translateEpoch == epoch, tab.built === web else { return }
                        _ = try? await web.callAsyncJavaScript(
                            "if (window.__searchTrInteractive) __searchTrInteractive.applyInput(reqId, text, err, token);",
                            arguments: ["reqId": reqId, "text": res.translated, "err": "", "token": token],
                            in: targetFrame, contentWorld: Web.world
                        )
                    } catch {
                        guard !Task.isCancelled, tab.translateEpoch == epoch, tab.built === web else { return }
                        _ = try? await web.callAsyncJavaScript(
                            "if (window.__searchTrInteractive) __searchTrInteractive.applyInput(reqId, text, err, token);",
                            arguments: ["reqId": reqId, "text": "", "err": error.localizedDescription, "token": token],
                            in: targetFrame, contentWorld: Web.world
                        )
                    }
                }
                tab.trackInteractiveTranslateTask(t)
            } else if said["selection"] != nil,
                      let reqId = (said["reqId"] as? NSNumber)?.intValue,
                      let text = said["text"] as? String {
                let hint = said["langHint"] as? String
                let token = said["token"] as? String ?? ""
                let targetFrame: WKFrameInfo? = frame.isMainFrame ? nil : frame
                let epoch = tab.translateEpoch
                let t = Task { @MainActor [weak tab, weak web] in
                    guard let tab, let web else { return }
                    do {
                        let res = try await PageTranslator.translateSnippet(text, in: tab, hint: hint)
                        guard !Task.isCancelled, tab.translateEpoch == epoch, tab.built === web else { return }
                        let label = "\(PageTranslator.displayName(res.from)) → \(PageTranslator.displayName(res.to))"
                        _ = try? await web.callAsyncJavaScript(
                            "if (window.__searchTrInteractive) __searchTrInteractive.applySelection(reqId, text, label, err, token);",
                            arguments: ["reqId": reqId, "text": res.translated, "label": label, "err": "", "token": token],
                            in: targetFrame, contentWorld: Web.world
                        )
                    } catch {
                        guard !Task.isCancelled, tab.translateEpoch == epoch, tab.built === web else { return }
                        let label = Language.shared.text("translate.selection.failed", fallback: "Translation failed")
                        _ = try? await web.callAsyncJavaScript(
                            "if (window.__searchTrInteractive) __searchTrInteractive.applySelection(reqId, text, label, err, token);",
                            arguments: ["reqId": reqId, "text": "", "label": label, "err": error.localizedDescription, "token": token],
                            in: targetFrame, contentWorld: Web.world
                        )
                    }
                }
                tab.trackInteractiveTranslateTask(t)
            } else if said["subtitle"] != nil,
                      let reqId = (said["reqId"] as? NSNumber)?.intValue,
                      let text = said["text"] as? String {
                let hint = said["langHint"] as? String
                let token = said["token"] as? String ?? ""
                let targetFrame: WKFrameInfo? = frame.isMainFrame ? nil : frame
                let epoch = tab.translateEpoch
                let t = Task { @MainActor [weak tab, weak web] in
                    guard let tab, let web else { return }
                    // Subtitles never pop a system language download sheet during playback.
                    guard let res = try? await PageTranslator.translateSnippet(text, in: tab, hint: hint, allowDownloadPrompt: false),
                          !Task.isCancelled, tab.translateEpoch == epoch, tab.built === web,
                          res.translated != text
                    else { return }
                    _ = try? await web.callAsyncJavaScript(
                        "if (window.__searchTrInteractive) __searchTrInteractive.applySubtitle(reqId, text, token);",
                        arguments: ["reqId": reqId, "text": res.translated, "token": token],
                        in: targetFrame, contentWorld: Web.world
                    )
                }
                tab.trackInteractiveTranslateTask(t)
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

    /// Switches an active translation between Bilingual and Translation Only
    /// instantly (or starts translating if inactive). Private tabs stay in memory.
    func toggleTranslationDisplayMode() {
        let current = translator?.options.mode ?? Shared.prefs.translateDisplayMode
        let next: TranslateDisplayMode = current == .bilingual ? .replace : .bilingual
        if shy {
            if let translator {
                translator.applyLivePreferences(mode: next)
            } else {
                PageTranslator.start(self, mode: next)
            }
        } else {
            Shared.prefs.translateDisplayMode = next
            if translator == nil {
                PageTranslator.start(self, mode: next)
            }
        }
    }

    /// Triggers selection translation popup in the frame holding the selection
    /// (last right-clicked frame first, then main frame and all known iframes).
    func translateSelection() {
        guard let web = built else { return }
        var candidates: [WKFrameInfo?] = []
        if let preferred = lastSelectionFrame {
            candidates.append(preferred)
        }
        candidates.append(nil)
        for f in translateFrames where f !== lastSelectionFrame {
            candidates.append(f)
        }
        Task { @MainActor [weak web] in
            guard let web else { return }
            for frame in candidates {
                if (try? await web.callAsyncJavaScript(
                    "return window.__searchTrInteractive ? __searchTrInteractive.translateSelection() : false;",
                    in: frame, contentWorld: Web.world
                )) as? Bool == true {
                    return
                }
            }
        }
    }

    func trackInteractiveTranslateTask(_ task: Task<Void, Never>) {
        translateInteractiveTasks.append(task)
        if translateInteractiveTasks.count > 24 {
            translateInteractiveTasks.removeAll { $0.isCancelled }
            if translateInteractiveTasks.count > 24 {
                let dropped = translateInteractiveTasks.removeFirst()
                dropped.cancel()
            }
        }
    }

    /// The page went: nothing to put back. Cancels all in-flight interactive
    /// translation tasks and bumps the navigation epoch so late replies never
    /// bleed onto the next page.
    func translationGone(sleeping: Bool) {
        translateEpoch &+= 1
        for t in translateInteractiveTasks { t.cancel() }
        translateInteractiveTasks.removeAll()
        lastSelectionFrame = nil
        if sleeping, let translator, let url = pageAddress {
            translateOnWake = (url, PageTranslator.code(translator.target))
        }
        translator?.end(restore: false)
        translation = nil
        translationProgress = (0, 0)
        translateFrames = []
    }

    func failTranslation(_ mark: TranslationMark) {
        translation = mark
        scheduleFailDismiss(mark)
    }

    func scheduleFailDismiss(_ mark: TranslationMark) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.translation == mark else { return }
            if self.translateMenuOpen {
                // Keep the error visible while the user is reading the popover.
                self.scheduleFailDismiss(mark)
            } else {
                self.translation = nil
            }
        }
    }

    /// Whether the page's language is one translated as it opens: always
    /// (Settings), or in this private tab only.
    func alwaysTranslates(_ code: String) -> Bool {
        if shy && translateLanguages.contains(code) { return true }
        return Shared.prefs.automaticTranslation && Shared.prefs.translateAlways.contains(code)
    }

    /// Always Translate <language>, on or off. A private tab keeps it to
    /// itself, written nowhere.
    func setAlwaysTranslates(_ code: String, _ on: Bool) {
        if shy {
            if on { translateLanguages.insert(code) } else { translateLanguages.remove(code) }
        } else {
            if on {
                Shared.prefs.translateAlways.insert(code)
                Shared.prefs.automaticTranslation = true
            } else {
                Shared.prefs.translateAlways.remove(code)
            }
        }
    }

    var translateHost: String? { TranslateSiteRule.host(from: pageAddress) }

    func alwaysTranslatesSite(_ host: String) -> Bool {
        if neverTranslatesSite(host) { return false }
        return shy ? translateAlwaysSites.contains(host) || Shared.prefs.translateAlwaysSites.contains(host)
                   : Shared.prefs.translateAlwaysSites.contains(host)
    }

    func neverTranslatesSite(_ host: String) -> Bool {
        shy ? translateNeverSites.contains(host) || Shared.prefs.translateNeverSites.contains(host)
            : Shared.prefs.translateNeverSites.contains(host)
    }

    func setAlwaysTranslatesSite(_ host: String, _ on: Bool) {
        if shy {
            if on {
                translateNeverSites.remove(host)
                translateAlwaysSites.insert(host)
            } else {
                translateAlwaysSites.remove(host)
            }
        } else {
            if on {
                Shared.prefs.translateNeverSites.remove(host)
                Shared.prefs.translateAlwaysSites.insert(host)
            } else {
                Shared.prefs.translateAlwaysSites.remove(host)
            }
        }
    }

    func setNeverTranslatesSite(_ host: String, _ on: Bool) {
        if shy {
            if on {
                translateAlwaysSites.remove(host)
                translateNeverSites.insert(host)
            } else {
                translateNeverSites.remove(host)
            }
        } else {
            if on {
                Shared.prefs.translateAlwaysSites.remove(host)
                Shared.prefs.translateNeverSites.insert(host)
            } else {
                Shared.prefs.translateNeverSites.remove(host)
            }
        }
    }

    /// A page has come in: pushes interactive config, then auto-translates if
    /// waking from sleep, on an always-translate site, or in an always-translate
    /// language (unless the site is in never-translate).
    func translateIfWanted() {
        guard let web = built else { return }
        PageTranslator.applyInteractiveConfig(to: web, frames: [nil] + translateFrames.map(Optional.some))
        guard PageTranslator.enabled, translator == nil, let url = pageAddress,
              ["http", "https", "file"].contains(url.scheme?.lowercased() ?? "")
        else { return }
        if let wake = translateOnWake {
            translateOnWake = nil
            if wake.url == url {
                PageTranslator.start(self, to: Locale.Language(identifier: wake.to))
                return
            }
        }
        let host = TranslateSiteRule.host(from: url)
        if let host, neverTranslatesSite(host) { return }
        let siteAlways = host.map(alwaysTranslatesSite) ?? false
        guard siteAlways || (Shared.prefs.automaticTranslation && !Shared.prefs.translateAlways.isEmpty)
                || (shy && !translateLanguages.isEmpty) else { return }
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
                guard let self, self.translator == nil, self.built === web, self.pageAddress == url,
                      let pair = (try? result.get()) as? [String], pair.count == 2,
                      let language = PageTranslator.detect(pair[1], hint: pair[0]),
                      !PageTranslator.same(language, PageTranslator.preferredTarget),
                      siteAlways || self.alwaysTranslates(PageTranslator.code(language))
                else { return }
                PageTranslator.start(self, from: language)
            }
        }
    }
}
