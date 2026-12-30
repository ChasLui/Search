import AppKit
import Combine
import SystemConfiguration

// Sync Macs through a folder (once "Sync with your other Macs"): a folder you choose.
//
// THE DECISION (17 Nov 2026): a folder, not iCloud's own APIs.
//   - CloudKit and NSUbiquitousKeyValueStore need an iCloud container and
//     the com.apple.developer.icloud-* / ubiquity-kvstore entitlements, tied
//     to a provisioning profile. Search.entitlements has none of them (only
//     camera, microphone, location and contacts); Search.passkeys.entitlements
//     adds only the web-browser passkey entitlement and its identifiers; and
//     build.sh signs a Developer ID build with one or the other. Taking that
//     route means a new Apple container, a new profile in every build and a
//     dependency on Apple's servers for a browser that has none of its own.
//   - The app is not sandboxed (no com.apple.security.app-sandbox), so a
//     folder chosen in an open panel is simply a path: no security-scoped
//     bookmark to keep.
//   So: Search writes small files into a folder the user picks — in iCloud
//   Drive, Dropbox, a shared disk — and whatever moves that folder between
//   Macs does the rest. No account, no server, nothing of ours in between.
//
// Off unless turned on (Settings › General › Sync and other devices ›
// Sync Macs through a folder; "Sync with your other Macs" until 1.0.20).
//
// In the folder, "Search Sync/<scope>/<device>.json": one file per Mac per
// scope, written only by that Mac, so two Macs never write the same file.
// The scopes: "app" for the settings below, and "profile-<id>" for each
// profile's spaces, pins and bookmarks — a profile's never mixes with
// another's. Each file is the whole merged view as that Mac last had it,
// item by item with stamps and tombstones (see SyncMerge.swift for the
// rules and the format).
//
// What syncs: spaces (name, colour or gradient, icon, order, and whether a
// space has sign-ins of its own — never the sign-ins themselves, its cookies,
// tabs or downloads folder), pins (each space's and the ones every space shows,
// their letter, name, page and order, and the folder among the pinned rows
// each is in), each space's pin folders (name, which one holds which, a live
// folder's feed; whether one is folded and a live folder's posts stay on
// each Mac), bookmarks, and the settings listed in SyncSettings. What never does: history, passwords, cookies and site data,
// open tabs that aren't pinned, tab groups (they hold open tabs), private
// windows, extensions, the downloads folder, window sizes.
//
// Profiles: Personal is the same profile on every Mac. Another profile syncs
// with the profile of the same id on another Mac; one made separately on each
// Mac has a different id and stays apart (making them across Macs is still
// to come).
//
// A pass runs a moment after anything synced changes here, when a file in
// the folder changes, every half minute, and when Search comes forward. It
// reads a handful of small files and writes this Mac's only if it changed.

enum SyncSettings {
    struct Setting {
        let key: String
        let read: @MainActor (Preferences) -> String?
        let write: @MainActor (Preferences, String) -> Void
    }

    /// The settings that follow you: how Search looks and behaves, not what
    /// belongs to this Mac (folders, window sizes, passwords, extensions).
    @MainActor static let all: [Setting] = [
        raw("look", \.look),
        raw("glyph", \.glyph),
        raw("search.engine", \.engine),
        coded("search.custom", \.customEngine),
        coded("search.customSuggest", \.customSuggest),
        coded("search.suggest", \.engineSuggests),
        coded("search.keywords", \.keywords),
        coded("spaces", \.usesSpaces),
        coded("pins.list", \.listsPins),
        // Pins keep their site with no switch since 27 Nov 2026 (Retired):
        // still sent, as Macs from before read it, but another Mac's old off
        // no longer turns it off here (a test world still takes it).
        retired(coded("pins.home", \.pinsGoHome)),
        raw("tabs.close.after", \.tabLife),
        raw("tabs.newPlace", \.newTabPlace),
        coded("tabs.shortcuts", \.showsTabShortcuts),
        coded("shield", \.shielded),
        coded("privacy.clickIDs", \.removesClickIDs),
        coded("privacy.gpc", \.sendsPrivacySignal),
        coded("bookmarks.bar", \.bookmarksBar),
        coded("bookmarks.side", \.bookmarksInSidebar),
        coded("quit.confirm", \.confirmsQuit),
    ]

    /// Their keys, readable anywhere (SyncItems.understood).
    static let known: Set<String> = [
        "look", "glyph", "search.engine", "search.custom", "search.customSuggest", "search.suggest",
        "search.keywords", "spaces",
        "pins.list", "pins.home", "tabs.close.after", "tabs.newPlace", "tabs.shortcuts", "shield",
        "privacy.clickIDs", "privacy.gpc", "bookmarks.bar", "bookmarks.side", "quit.confirm",
    ]

    /// A setting whose switch was taken out: read and sent as before, never
    /// taken from another Mac outside a test world.
    private static func retired(_ setting: Setting) -> Setting {
        Setting(key: setting.key, read: setting.read, write: { prefs, text in
            if Retired.synced { setting.write(prefs, text) }
        })
    }

    private static func coded<T: Codable & Equatable>(_ key: String, _ path: ReferenceWritableKeyPath<Preferences, T>) -> Setting {
        Setting(key: key, read: { SyncMerge.text($0[keyPath: path]) }, write: { prefs, text in
            guard let value = SyncMerge.value(T.self, text), prefs[keyPath: path] != value else { return }
            prefs[keyPath: path] = value
        })
    }

    private static func raw<T: RawRepresentable & Equatable>(_ key: String, _ path: ReferenceWritableKeyPath<Preferences, T>) -> Setting
        where T.RawValue: Codable {
        Setting(key: key, read: { SyncMerge.text($0[keyPath: path].rawValue) }, write: { prefs, text in
            guard let raw = SyncMerge.value(T.RawValue.self, text), let value = T(rawValue: raw),
                  prefs[keyPath: path] != value else { return }
            prefs[keyPath: path] = value
        })
    }

    /// Settings whose default has changed. On a Mac where one was never
    /// chosen, the new default is not a choice: it must not be stamped as an
    /// edit and win over a value another Mac chose. Until chosen here, such a
    /// setting reads as what the Macs last agreed (`agreed`), and is taken.
    static let defaultChanged: Set<String> = ["glyph"]

    @MainActor static func items(_ prefs: Preferences, agreed: [String: String] = [:],
                                 store: UserDefaults = Store.settings) -> [String: String] {
        var out: [String: String] = [:]
        for setting in all {
            let key = "set:" + setting.key
            if defaultChanged.contains(setting.key), store.object(forKey: setting.key) == nil, let held = agreed[key] {
                out[key] = held
            } else {
                out[key] = setting.read(prefs)
            }
        }
        return out
    }

    @MainActor static func apply(_ live: [String: String], to prefs: Preferences) {
        for setting in all {
            if let text = live["set:" + setting.key] { setting.write(prefs, text) }
        }
    }
}

@MainActor
final class Sync: ObservableObject {
    static let shared = Sync()

    /// The folder chosen; nil while sync is off.
    @Published private(set) var folder: URL?
    @Published private(set) var lastSynced: Date?
    /// Why the last pass couldn't run, for Settings.
    @Published private(set) var problem: String?
    /// The other Macs whose files were read, by name.
    @Published private(set) var others: [String] = []

    var on: Bool { folder != nil }

    nonisolated static let folderKey = "sync.folder"
    nonisolated static let deviceKey = "sync.device"
    /// ThisMac.fingerprint of the Mac that made sync.device.
    nonisolated static let deviceMacKey = "sync.device.mac"
    /// The folder Search makes inside the one chosen.
    nonisolated static let inside = "Search Sync"

    /// This Mac's id in the folder: made once, kept with the settings, so
    /// each test world (SEARCH_PROBE=<name>) is a Mac of its own.
    let device: String = Sync.device(in: Store.settings, mac: ThisMac.fingerprint)

    /// This Mac's id, made once. Settings copied from another Mac
    /// (Migration Assistant) carry that Mac's: both would write the same
    /// file in the folder, so this one makes its own (ICloudLedger.claimed).
    nonisolated static func device(in defaults: UserDefaults, mac: String?) -> String {
        let keptMac = defaults.string(forKey: deviceMacKey)
        if let kept = defaults.string(forKey: deviceKey), !kept.isEmpty, keptMac == nil || mac == nil || keptMac == mac {
            if keptMac == nil, let mac { defaults.set(mac, forKey: deviceMacKey) }
            return kept
        }
        let made = UUID().uuidString
        defaults.set(made, forKey: deviceKey)
        if let mac { defaults.set(mac, forKey: deviceMacKey) }
        return made
    }

    private var bag: Set<AnyCancellable> = []
    private var timer: Timer?
    private var pending: DispatchWorkItem?
    private var watchers: [String: DispatchSourceFileSystemObject] = [:]
    private var running = false
    private var generation = 0
    private var appLocalVersion = 1
    private var profileLocalVersion = 1
    private var cleanScopes: [String: CleanState] = [:]
    private var suppressWatcherUntil: [String: TimeInterval] = [:]
    private(set) var fullPassesCount = 0
    private(set) var skippedPassesCount = 0
    private(set) var watcherSuppressedCount = 0

    private struct CleanState: Sendable {
        let localVersion: Int
        let macName: String
        let stateStamp: FileStamp?
        let ownStamp: FileStamp?
        let remoteStamps: [String: FileStamp]
        let names: [String]
        let lastFullPassAt: TimeInterval
    }

    private init() {}

    // MARK: - on and off

    /// At launch: carries on if it was on.
    func start() {
        guard folder == nil, let path = Store.settings.string(forKey: Sync.folderKey), !path.isEmpty else { return }
        folder = URL(fileURLWithPath: path, isDirectory: true)
        begin()
    }

    /// The switch turned on: a folder asked for, then the first pass.
    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.message = Language.shared.text("panel.sync.message", fallback: "Choose a folder your Macs share, in iCloud Drive or Dropbox for example. Turn on sync with the same folder in Search on each Mac.")
        panel.prompt = Language.shared.text("panel.sync.prompt", fallback: "Sync Here")
        let drive = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        if FileManager.default.fileExists(atPath: drive.path) { panel.directoryURL = drive }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        turnOn(url)
    }

    func turnOn(_ url: URL) {
        stop()
        // Always as a Mac joining: what it agreed with another folder, or
        // with this one long ago, says nothing about what is there now.
        for scope in scopes { try? FileManager.default.removeItem(at: Sync.stateFile(scope)) }
        Store.settings.set(url.path, forKey: Sync.folderKey)
        folder = url
        begin()
    }

    /// Off: this Mac's files leave the folder and what it had agreed is
    /// forgotten, so turning it on again starts as a Mac joining. What is in
    /// the browser stays as it is.
    func turnOff() {
        if let root {
            for scope in scopes {
                try? FileManager.default.removeItem(at: root.appendingPathComponent(scope).appendingPathComponent(device + ".json"))
            }
        }
        for scope in scopes { try? FileManager.default.removeItem(at: Sync.stateFile(scope)) }
        stop()
        Store.settings.removeObject(forKey: Sync.folderKey)
        folder = nil
        lastSynced = nil
        problem = nil
        others = []
    }

    private func begin() {
        cleanScopes.removeAll()
        suppressWatcherUntil.removeAll()
        appLocalVersion += 1
        profileLocalVersion += 1
        let pokeProfile: (Notification) -> Void = { [weak self] _ in
            guard let self else { return }
            self.profileLocalVersion += 1
            self.schedule()
        }
        for name in [Spaces.changed, Pins.changed, Bookmarks.saved] {
            NotificationCenter.default.publisher(for: name).sink(receiveValue: pokeProfile).store(in: &bag)
        }
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.schedule() }
            .store(in: &bag)
        let prefs = Shared.prefs
        let prefChanged: [AnyPublisher<Void, Never>] = [
            prefs.$look.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$glyph.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$engine.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$customEngine.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$customSuggest.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$engineSuggests.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$keywords.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$usesSpaces.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$listsPins.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$pinsGoHome.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$tabLife.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$newTabPlace.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$showsTabShortcuts.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$shielded.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$removesClickIDs.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$sendsPrivacySignal.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$bookmarksBar.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$bookmarksInSidebar.dropFirst().map { _ in () }.eraseToAnyPublisher(),
            prefs.$confirmsQuit.dropFirst().map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(prefChanged).sink { [weak self] in
            guard let self else { return }
            self.appLocalVersion += 1
            self.schedule()
        }.store(in: &bag)
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pass() }
        }
        timer?.tolerance = 5
        schedule(after: 1)
    }

    private func stop() {
        generation += 1
        bag.removeAll()
        timer?.invalidate()
        timer = nil
        pending?.cancel()
        pending = nil
        for watcher in watchers.values { watcher.cancel() }
        watchers = [:]
        cleanScopes.removeAll()
        suppressWatcherUntil.removeAll()
    }

    /// A pass a moment from now; anything else that changes meanwhile joins it.
    private func schedule(after delay: TimeInterval = 2) {
        guard on, !running else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.pass() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - where

    private var root: URL? { folder?.appendingPathComponent(Sync.inside, isDirectory: true) }

    private var scopes: [String] { ["app"] + Profiles.shared.list.map { Sync.scope($0.id) } }

    nonisolated static func scope(_ profile: UUID) -> String { "profile-" + profile.uuidString }

    /// What this Mac last agreed with the folder, per scope: in Search's own
    /// folder, never in the shared one.
    nonisolated static func stateFile(_ scope: String) -> URL { Store.file("sync-\(scope).json") }

    // MARK: - a pass

    /// A pass: the reading, decoding, encoding and writing off the main
    /// thread, only the merge and what it changes here on it. All on the
    /// main thread, a profile with a thousand pins froze the window for a
    /// fifth of a second every time a pass followed a click (a space
    /// switched, a tab moved).
    func pass() {
        guard !running else { return }
        Task { @MainActor [weak self] in
            await self?.runPass()
        }
    }

    func runPass() async {
        guard let folder, let root, !running else { return }
        pending?.cancel()
        pending = nil
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue else {
            problem = "The folder isn\u{2019}t there"
            return
        }
        running = true
        defer { running = false }
        let prefs = Shared.prefs
        let profiles = Profiles.shared.list.map(\.id)
        let started = generation
        var seen = Set<String>()
        seen.formUnion(await run(scope: "app", in: root, current: { SyncSettings.items(prefs, agreed: $0) }, apply: { live in
            SyncSettings.apply(live, to: prefs)
        }, always: true, live: { [weak self] in
            Sync.carriesOn(started: started, now: self?.generation, profile: nil, profiles: [])
        }))
        if profiles.count <= 1 {
            for id in profiles where generation == started {
                guard let profile = Profiles.shared.list.first(where: { $0.id == id }) else { continue }
                seen.formUnion(await runProfile(profile, in: root, prefetched: nil, live: { [weak self] in
                    Sync.carriesOn(started: started, now: self?.generation, profile: id, profiles: Profiles.shared.list.map(\.id))
                }))
            }
        } else {
            let device = self.device
            let localVer = self.profileLocalVersion
            let macName = Sync.macName
            let now = Date().timeIntervalSince1970
            let cleanMap = self.cleanScopes
            let prefetched: [UUID: ReadOutcome] = await withTaskGroup(of: (UUID, ReadOutcome).self) { group in
                for id in profiles {
                    let scope = Sync.scope(id)
                    let scopeFolder = root.appendingPathComponent(scope, isDirectory: true)
                    let stateURL = Sync.stateFile(scope)
                    let own = scopeFolder.appendingPathComponent(device + ".json")
                    let clean = cleanMap[scope]
                    group.addTask(priority: .utility) {
                        let outcome = Sync.readOrSkip(folder: scopeFolder, state: stateURL, own: own, scope: scope,
                                                      device: device, clean: clean, localVersion: localVer,
                                                      macName: macName, now: now)
                        return (id, outcome)
                    }
                }
                var out: [UUID: ReadOutcome] = [:]
                for await (id, outcome) in group { out[id] = outcome }
                return out
            }
            for id in profiles where generation == started {
                guard let profile = Profiles.shared.list.first(where: { $0.id == id }) else { continue }
                seen.formUnion(await runProfile(profile, in: root, prefetched: prefetched[id], live: { [weak self] in
                    Sync.carriesOn(started: started, now: self?.generation, profile: id, profiles: Profiles.shared.list.map(\.id))
                }))
            }
        }
        guard generation == started else { return }
        others = seen.sorted()
        if problem == nil { lastSynced = Date() }
    }

    /// Whether a pass carries on after waiting on the disk: not once sync was
    /// turned off, on again or to another folder (`now` moved on from
    /// `started`), nor for a profile deleted meanwhile, whose spaces, pins
    /// and bookmarks it would bring back.
    nonisolated static func carriesOn(started: Int, now: Int?, profile: UUID?, profiles: [UUID]) -> Bool {
        guard now == started else { return false }
        guard let profile else { return true }
        return profiles.contains(profile)
    }

    private struct Read: Sendable {
        var made = true
        var state: [String: SyncEntry]?
        var theirs: [[String: SyncEntry]] = []
        var names: [String] = []
        var written: SyncFile?
        var stateStamp: FileStamp?
        var ownStamp: FileStamp?
        var remoteStamps: [String: FileStamp] = [:]
    }

    private enum ReadOutcome: Sendable {
        case skipped(names: [String])
        case loaded(Read)
    }

    private nonisolated static let readCacheLock = NSLock()
    nonisolated(unsafe) private static var stateCache: [String: (stamp: FileStamp, value: [String: SyncEntry])] = [:]
    nonisolated(unsafe) private static var fileCache: [String: (stamp: FileStamp, scope: String, value: SyncFile)] = [:]

    nonisolated private static func storeCachedState(_ url: URL, stamp: FileStamp, value: [String: SyncEntry]) {
        readCacheLock.lock()
        stateCache[url.path] = (stamp, value)
        readCacheLock.unlock()
    }

    nonisolated private static func storeCachedFile(_ url: URL, stamp: FileStamp, scope: String, value: SyncFile) {
        readCacheLock.lock()
        fileCache[url.path] = (stamp, scope, value)
        readCacheLock.unlock()
    }

    nonisolated private static func cachedFileIfMatching(_ url: URL, stamp: FileStamp, scope: String) -> SyncFile? {
        readCacheLock.lock()
        defer { readCacheLock.unlock() }
        if let cached = fileCache[url.path], cached.stamp == stamp, cached.scope == scope {
            return cached.value
        }
        return nil
    }

    nonisolated private static func readCachedState(_ url: URL, knownStamp: FileStamp? = nil) -> [String: SyncEntry]? {
        let path = url.path
        guard let stamp = knownStamp ?? FileStamp.of(path) else {
            readCacheLock.lock()
            stateCache.removeValue(forKey: path)
            readCacheLock.unlock()
            return nil
        }
        readCacheLock.lock()
        if let cached = stateCache[path], cached.stamp == stamp {
            let value = cached.value
            readCacheLock.unlock()
            return value
        }
        readCacheLock.unlock()
        guard let data = try? Data(contentsOf: url), let decoded = SyncMerge.decodeState(data) else { return nil }
        readCacheLock.lock()
        stateCache[path] = (stamp, decoded)
        readCacheLock.unlock()
        return decoded
    }

    nonisolated private static func readCachedFile(_ url: URL, scope: String, maxSize: Int? = nil, knownStamp: FileStamp? = nil) -> SyncFile? {
        let path = url.path
        guard let stamp = knownStamp ?? FileStamp.of(path) else {
            readCacheLock.lock()
            fileCache.removeValue(forKey: path)
            readCacheLock.unlock()
            return nil
        }
        if let maxSize, stamp.size >= maxSize { return nil }
        readCacheLock.lock()
        if let cached = fileCache[path], cached.stamp == stamp, cached.scope == scope {
            let value = cached.value
            readCacheLock.unlock()
            return value
        }
        readCacheLock.unlock()
        guard let data = try? Data(contentsOf: url) else { return nil }
        if let maxSize, data.count >= maxSize { return nil }
        guard let decoded = SyncMerge.decode(data, scope: scope) else { return nil }
        readCacheLock.lock()
        fileCache[path] = (stamp, scope, decoded)
        readCacheLock.unlock()
        return decoded
    }

    nonisolated private static func readOrSkip(folder: URL, state stateURL: URL, own: URL, scope: String, device: String,
                                               clean: CleanState?, localVersion: Int, macName: String, now: TimeInterval) -> ReadOutcome {
        let files = FileManager.default
        if access(folder.path, F_OK) != 0 {
            do {
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                var failed = Read()
                failed.made = false
                return .loaded(failed)
            }
        }
        let stateStamp = FileStamp.of(stateURL.path)
        let ownStamp = FileStamp.of(own.path)
        let ownName = own.lastPathComponent
        let entries = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var remoteURLs: [(name: String, url: URL, stamp: FileStamp)] = []
        var remoteStamps: [String: FileStamp] = [:]
        var hasPlaceholders = false
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix("."), name.hasSuffix(".json.icloud") {
                try? files.startDownloadingUbiquitousItem(at: url)
                hasPlaceholders = true
                continue
            }
            guard name.hasSuffix(".json"), name != ownName else { continue }
            if let stamp = FileStamp.of(url.path) {
                remoteStamps[name] = stamp
                remoteURLs.append((name, url, stamp))
            }
        }
        if let clean, !hasPlaceholders,
           clean.localVersion == localVersion,
           clean.macName == macName,
           clean.stateStamp == stateStamp,
           clean.ownStamp == ownStamp,
           clean.remoteStamps == remoteStamps,
           now - clean.lastFullPassAt < 300 {
            return .skipped(names: clean.names)
        }
        var out = Read()
        out.stateStamp = stateStamp
        out.ownStamp = ownStamp
        out.remoteStamps = remoteStamps
        out.state = readCachedState(stateURL, knownStamp: stateStamp)
        for item in remoteURLs {
            if let cached = cachedFileIfMatching(item.url, stamp: item.stamp, scope: scope) {
                guard cached.device != device else { continue }
                out.theirs.append(cached.items)
                out.names.append(cached.name ?? "Another Mac")
                continue
            }
            if let status = try? item.url.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus,
               status != .current {
                try? files.startDownloadingUbiquitousItem(at: item.url)
                continue
            }
            guard let file = readCachedFile(item.url, scope: scope, maxSize: 32 << 20, knownStamp: item.stamp),
                  file.device != device
            else { continue }
            out.theirs.append(file.items)
            out.names.append(file.name ?? "Another Mac")
        }
        out.written = readCachedFile(own, scope: scope, knownStamp: ownStamp)
        return .loaded(out)
    }

    private static func snapshotProfile(_ profile: UUID) -> SyncProfileSnapshot {
        let spaces = Spaces.read(profile: profile)
        var bySpace: [UUID: [PinDef]] = [:]
        var folders: [UUID: [PinFolder]] = [:]
        for space in spaces {
            let defs = Pins.defs(space.id)
            if !defs.isEmpty { bySpace[space.id] = defs }
            let kept = PinFolders.folders(space.id)
            if !kept.isEmpty { folders[space.id] = kept }
        }
        return SyncProfileSnapshot(
            spaces: spaces,
            bySpace: bySpace,
            sharedPins: Pins.shared(profile),
            folders: folders,
            bookmarks: Profiles.bookmarks(profile).roots
        )
    }

    nonisolated private static func buildProfileItems(_ snapshot: SyncProfileSnapshot, base: [String: String]) -> [String: String] {
        var out = SyncItems.spaces(snapshot.spaces, base: base)
        out.merge(SyncItems.pins(bySpace: snapshot.bySpace, shared: snapshot.sharedPins, base: base)) { a, _ in a }
        out.merge(SyncItems.pinFolders(snapshot.folders)) { a, _ in a }
        out.merge(SyncItems.bookmarks(snapshot.bookmarks)) { a, _ in a }
        return out
    }

    private func runProfile(_ profile: Profile, in root: URL, prefetched: ReadOutcome?, live: () -> Bool) async -> [String] {
        let scope = Sync.scope(profile.id)
        let folder = root.appendingPathComponent(scope, isDirectory: true)
        let stateURL = Sync.stateFile(scope)
        let device = self.device
        let own = folder.appendingPathComponent(device + ".json")
        let localVer = self.profileLocalVersion
        let macName = Sync.macName
        let now = Date().timeIntervalSince1970
        let clean = self.cleanScopes[scope]
        let outcome: ReadOutcome
        if let prefetched {
            outcome = prefetched
        } else {
            outcome = await Task.detached(priority: .utility) {
                Sync.readOrSkip(folder: folder, state: stateURL, own: own, scope: scope, device: device,
                                clean: clean, localVersion: localVer, macName: macName, now: now)
            }.value
        }
        guard live() else { return [] }
        switch outcome {
        case .skipped(let names):
            problem = nil
            watch(folder, scope: scope)
            skippedPassesCount += 1
            return names
        case .loaded(let got):
            guard got.made else {
                problem = "Search can\u{2019}t write in that folder"
                return []
            }
            problem = nil
            watch(folder, scope: scope)
            fullPassesCount += 1
            let snapshotVer = self.profileLocalVersion
            let snapshot = Sync.snapshotProfile(profile.id)
            let computed = await Task.detached(priority: .utility) { () -> (here: [String: String], merged: [String: SyncEntry], liveMap: [String: String], name: String) in
                let base = got.state ?? [:]
                let here = Sync.buildProfileItems(snapshot, base: SyncMerge.live(base))
                let merged = SyncMerge.pass(current: here, base: got.state, theirs: got.theirs, device: device, now: now,
                                            understood: SyncItems.understood)
                return (here, merged, SyncMerge.live(merged), macName)
            }.value
            guard live() else { return [] }
            let base = got.state ?? [:]
            let appliedChanges = computed.liveMap != computed.here
            if appliedChanges { Sync.apply(computed.liveMap, to: profile) }
            let newFile = got.written?.items != computed.merged || got.written?.name != computed.name
            let changed = computed.merged != base
            if !changed && !newFile {
                if !appliedChanges && self.profileLocalVersion == snapshotVer {
                    cleanScopes[scope] = CleanState(
                        localVersion: snapshotVer, macName: computed.name, stateStamp: got.stateStamp,
                        ownStamp: got.ownStamp, remoteStamps: got.remoteStamps, names: got.names, lastFullPassAt: now
                    )
                }
                return got.names
            }
            let started = generation
            if newFile {
                suppressWatcherUntil[scope] = ProcessInfo.processInfo.systemUptime + 1.0
            }
            let writtenStamps: (state: FileStamp?, own: FileStamp?) = await Task.detached(priority: .utility) {
                var newStateStamp = got.stateStamp
                var newOwnStamp = got.ownStamp
                if changed, let data = SyncMerge.encodeState(computed.merged) {
                    try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if (try? data.write(to: stateURL, options: .atomic)) != nil,
                       let stamp = FileStamp.of(stateURL.path) {
                        Sync.storeCachedState(stateURL, stamp: stamp, value: computed.merged)
                        newStateStamp = stamp
                    }
                }
                if newFile {
                    let file = SyncFile(format: SyncMerge.format, device: device, name: computed.name, scope: scope, written: now, items: computed.merged)
                    if let data = SyncMerge.encode(file),
                       (try? data.write(to: own, options: .atomic)) != nil,
                       let stamp = FileStamp.of(own.path) {
                        Sync.storeCachedFile(own, stamp: stamp, scope: scope, value: file)
                        newOwnStamp = stamp
                    }
                }
                return (newStateStamp, newOwnStamp)
            }.value
            if generation != started {
                if changed { try? FileManager.default.removeItem(at: stateURL) }
                if newFile { try? FileManager.default.removeItem(at: own) }
                return []
            }
            if !appliedChanges && self.profileLocalVersion == snapshotVer {
                cleanScopes[scope] = CleanState(
                    localVersion: snapshotVer, macName: computed.name, stateStamp: writtenStamps.state,
                    ownStamp: writtenStamps.own, remoteStamps: got.remoteStamps, names: got.names, lastFullPassAt: now
                )
            }
            return got.names
        }
    }

    private func run(scope: String, in root: URL, current: ([String: String]) -> [String: String],
                     apply: ([String: String]) -> Void, always: Bool = false,
                     live: () -> Bool) async -> [String] {
        let folder = root.appendingPathComponent(scope, isDirectory: true)
        let stateURL = Sync.stateFile(scope)
        let device = self.device
        let own = folder.appendingPathComponent(device + ".json")
        let localVer = self.appLocalVersion
        let macName = Sync.macName
        let now = Date().timeIntervalSince1970
        let clean = self.cleanScopes[scope]
        let outcome = await Task.detached(priority: .utility) {
            Sync.readOrSkip(folder: folder, state: stateURL, own: own, scope: scope, device: device,
                            clean: clean, localVersion: localVer, macName: macName, now: now)
        }.value
        guard live() else { return [] }
        switch outcome {
        case .skipped(let names):
            problem = nil
            watch(folder, scope: scope)
            skippedPassesCount += 1
            return names
        case .loaded(let got):
            guard got.made else {
                problem = "Search can\u{2019}t write in that folder"
                return []
            }
            problem = nil
            watch(folder, scope: scope)
            fullPassesCount += 1
            let snapshotVer = self.appLocalVersion
            let base = got.state ?? [:]
            let here = current(SyncMerge.live(base))
            let merged = SyncMerge.pass(current: here, base: got.state, theirs: got.theirs, device: device, now: now,
                                        understood: SyncItems.understood)
            let liveMap = SyncMerge.live(merged)
            if liveMap != here || always { apply(liveMap) }
            let newFile = got.written?.items != merged || got.written?.name != macName
            let changed = merged != base
            if !changed && !newFile {
                if self.appLocalVersion == snapshotVer {
                    cleanScopes[scope] = CleanState(
                        localVersion: snapshotVer, macName: macName, stateStamp: got.stateStamp,
                        ownStamp: got.ownStamp, remoteStamps: got.remoteStamps, names: got.names, lastFullPassAt: now
                    )
                }
                return got.names
            }
            let started = generation
            if newFile {
                suppressWatcherUntil[scope] = ProcessInfo.processInfo.systemUptime + 1.0
            }
            let writtenStamps: (state: FileStamp?, own: FileStamp?) = await Task.detached(priority: .utility) {
                var newStateStamp = got.stateStamp
                var newOwnStamp = got.ownStamp
                if changed, let data = SyncMerge.encodeState(merged) {
                    try? FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if (try? data.write(to: stateURL, options: .atomic)) != nil,
                       let stamp = FileStamp.of(stateURL.path) {
                        Sync.storeCachedState(stateURL, stamp: stamp, value: merged)
                        newStateStamp = stamp
                    }
                }
                if newFile {
                    let file = SyncFile(format: SyncMerge.format, device: device, name: macName, scope: scope, written: now, items: merged)
                    if let data = SyncMerge.encode(file),
                       (try? data.write(to: own, options: .atomic)) != nil,
                       let stamp = FileStamp.of(own.path) {
                        Sync.storeCachedFile(own, stamp: stamp, scope: scope, value: file)
                        newOwnStamp = stamp
                    }
                }
                return (newStateStamp, newOwnStamp)
            }.value
            if generation != started {
                if changed { try? FileManager.default.removeItem(at: stateURL) }
                if newFile { try? FileManager.default.removeItem(at: own) }
                return []
            }
            if self.appLocalVersion == snapshotVer {
                cleanScopes[scope] = CleanState(
                    localVersion: snapshotVer, macName: macName, stateStamp: writtenStamps.state,
                    ownStamp: writtenStamps.own, remoteStamps: got.remoteStamps, names: got.names, lastFullPassAt: now
                )
            }
            return got.names
        }
    }

    private func watch(_ folder: URL, scope: String) {
        guard watchers[scope] == nil else { return }
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let ownName = device + ".json"
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let until = self.suppressWatcherUntil[scope],
                   ProcessInfo.processInfo.systemUptime < until,
                   let clean = self.cleanScopes[scope] {
                    let expected = clean.remoteStamps
                    let started = self.generation
                    Task.detached(priority: .utility) { [weak self] in
                        let entries = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
                        var current: [String: FileStamp] = [:]
                        var hasPlaceholder = false
                        for url in entries {
                            let name = url.lastPathComponent
                            if name.hasPrefix("."), name.hasSuffix(".json.icloud") {
                                hasPlaceholder = true
                                break
                            }
                            guard name.hasSuffix(".json"), name != ownName else { continue }
                            if let stamp = FileStamp.of(url.path) { current[name] = stamp }
                        }
                        let unchanged = !hasPlaceholder && current == expected
                        await MainActor.run { [weak self] in
                            guard let self, self.generation == started else { return }
                            if unchanged {
                                self.watcherSuppressedCount += 1
                            } else {
                                self.schedule()
                            }
                        }
                    }
                    return
                }
                self.schedule()
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watchers[scope] = source
    }

    private nonisolated static let macNameLock = NSLock()
    nonisolated(unsafe) private static var cachedMacName: (value: String, expires: TimeInterval)?

    nonisolated static var macName: String {
        let now = Date().timeIntervalSinceReferenceDate
        macNameLock.lock()
        if let cached = cachedMacName, now < cached.expires {
            let value = cached.value
            macNameLock.unlock()
            return value
        }
        macNameLock.unlock()
        let fresh = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
        macNameLock.lock()
        cachedMacName = (fresh, now + 60)
        macNameLock.unlock()
        return fresh
    }

    static func items(of profile: UUID, base: [String: String]) -> [String: String] {
        buildProfileItems(snapshotProfile(profile), base: base)
    }

    static func apply(_ live: [String: String], to profile: Profile) {
        let id = profile.id
        let home = profile.home
        let local = Spaces.read(profile: id)
        let spaces = SyncItems.applySpaces(live, to: local, profile: id, home: home)
        let keepIDs = Set(spaces.map(\.id))
        var removedAny = false
        for gone in local where !keepIDs.contains(gone.id) {
            removeSpace(gone, profile: id)
            removedAny = true
        }
        let currentSpaces = removedAny ? Spaces.read(profile: id) : local
        if spaces != currentSpaces {
            Store.settings.set(true, forKey: "spaces.orderKept")
            Spaces.write(spaces, profile: id)
        }

        let spaceIDs = spaces.map(\.id)
        var localFoldersBySpace: [UUID: [PinFolder]] = [:]
        var localPins: [UUID: [PinDef]] = [:]
        for space in spaces {
            localFoldersBySpace[space.id] = PinFolders.folders(space.id)
            localPins[space.id] = Pins.defs(space.id)
        }
        let mergedFolders = SyncItems.applyPinFolders(live, spaces: spaceIDs, localBySpace: localFoldersBySpace)
        for space in spaces {
            let localFolders = localFoldersBySpace[space.id] ?? []
            let folders = PinTree.sanitized(mergedFolders[space.id] ?? [])
            if folders != localFolders { PinFolders.set(space.id, folders, from: nil) }
        }

        let pins = SyncItems.applyPins(live, spaces: spaceIDs, local: localPins, localShared: Pins.shared(id))
        Pins.adopt(pins.bySpace, in: spaceIDs, shared: pins.shared, profile: id)

        Profiles.bookmarks(id).adopt(SyncItems.applyBookmarks(live))
    }

    /// A space deleted on another Mac: as Delete Space does here — its tabs,
    /// its pins, and, for one with sign-ins of its own, those too.
    private static func removeSpace(_ space: Space, profile: UUID) {
        if let window = Browsers.all.first(where: { $0.profileID == profile && !$0.isPopup && $0.spaces.contains { $0.id == space.id } }) {
            window.deleteSpace(space.id, bySync: true)
            return
        }
        Spaces.write(Spaces.read(profile: profile).filter { $0.id != space.id }, profile: profile)
        Session.erase(space: space.id, .bySync)
        Pins.forget(space.id)
        Twins.forget(space.id)
        if space.sharesSignIns != true { Spaces.erase(space.id) }
    }

    // MARK: - for Settings

    /// Where, and when last, in a line.
    var summary: String {
        guard let folder else { return "" }
        var place = folder.path
        let drive = NSHomeDirectory() + "/Library/Mobile Documents/com~apple~CloudDocs"
        if place.hasPrefix(drive) { place = "iCloud Drive" + place.dropFirst(drive.count) }
        place = place.replacingOccurrences(of: NSHomeDirectory(), with: "~")
        if let problem {
            let language = Language.shared
            let reason = language.effective == .english ? problem.lowercased() : language.text(problem, fallback: problem)
            return language.format("sync.problem", fallback: "%1$@: %2$@", place, reason)
        }
        guard let lastSynced else { return place }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Language.shared.locale
        let when = formatter.localizedString(for: lastSynced, relativeTo: Date())
        let with = others.isEmpty ? Language.shared.text("sync.no_other_mac", fallback: "no other Mac yet") : others.joined(separator: ", ")
        return Language.shared.format("sync.summary", fallback: "%1$@ · %2$@ · %3$@", place, with, when)
    }
}

private struct SyncProfileSnapshot: @unchecked Sendable {
    let spaces: [Space]
    let bySpace: [UUID: [PinDef]]
    let sharedPins: [PinDef]
    let folders: [UUID: [PinFolder]]
    let bookmarks: [Bookmark]
}
