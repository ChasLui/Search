import CryptoKit
import Darwin
import ImageIO
import SwiftUI
import WebKit

// A site's own icon, for the tabs that are set to wear one.
//
// WebKit doesn't hand these over, so the page is asked what it declares and
// the best of those is fetched once and kept as a small PNG next to the
// history. A tab brought back from yesterday's session has its icon before it
// has a page; a tab on a site never seen before shows a letter until the icon
// arrives, which is a second or so.

@MainActor
final class Favicons {
    static let shared = Favicons()

    /// Called with a site whenever one of its pages gets an icon, so every
    /// tab on that site can put on the one that is now its own.
    var arrived: ((String) -> Void)?

    /// Said each time a site's icon arrives, for what draws icons straight
    /// from the cache rather than from a tab: the bookmarks, on the bar and
    /// in the column. They read `cached` as they draw, and nothing drew them
    /// again when an icon came, so after Clear History a bookmark's icon
    /// stayed a letter until the pointer went over it.
    let arrivals = Arrivals()

    final class Arrivals: ObservableObject {
        @Published private(set) var count = 0
        func tell() { count &+= 1 }
    }

    /// What a page was last seen wearing: the icon it declared in each look,
    /// by that icon's name on disk (see `ident`), and when. `seen` is 0 for
    /// one that stands for the whole site without a page having said so: an
    /// import, or an icon kept before pages were.
    private struct Page: Codable, Sendable {
        var light: String?
        var dark: String?
        var seen: Double
    }

    private struct Validator: Codable, Sendable {
        var etag: String?
        var lastModified: String?
    }

    private struct Meta: Codable, Sendable {
        var validators: [String: Validator] = [:]
        var negative: [String: Double] = [:]
    }

    private struct FlightKey: Hashable {
        let url: URL
        let shy: Bool
    }

    private struct DecodeKey: Hashable {
        let url: URL
        let dark: Bool
        let shy: Bool
    }

    private enum FlightResult: Sendable {
        case response(Data, URLResponse)
        case unreachable
    }

    private enum CandidateOutcome {
        case ready(ident: String, image: NSImage)
        case failed(status: Int?)
        case unreachable
    }

    private var pages: [String: [String: Page]] = [:]
    private var shyPages: [String: [String: Page]] = [:]
    private var validators: [String: Validator] = [:]
    private var negative: [String: Double] = [:]
    private var inFlight: [FlightKey: Task<FlightResult, Never>] = [:]
    private var decodeFlight: [DecodeKey: Task<CandidateOutcome, Never>] = [:]
    private static let negativeTTL: TimeInterval = 86_400
    private static let negativeLimit = 2000
    private static let hedgeDelay: Duration = .milliseconds(350)
    private struct LookupKey: Hashable {
        let dark: Bool
        let shy: Bool
        let page: String?
    }
    private final class Lookup {
        weak var image: NSImage?
        let missing: Bool
        init(_ image: NSImage?) { self.image = image; missing = image == nil }
    }
    private var lookups: [String: [LookupKey: Lookup]] = [:]
    private var loaded = false
    private var saving = false
    private var dropped: Set<String> = []

    private func invalidateLookups(for site: String) {
        lookups.removeValue(forKey: site)
        let other = site.hasPrefix("www.") ? String(site.dropFirst(4)) : "www." + site
        lookups.removeValue(forKey: other)
    }

    private let memory: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()
    /// Private icons have no disk copy to return to if their drawing is evicted.
    private var shyImages: [String: Data] = [:]
    /// A drawing can be evicted before its file has finished being written.
    private var pendingImages: [String: Data] = [:]
    private var busy: Set<String> = []
    private var missing: Set<String> = []
    /// Icon addresses that came back with nothing usable this session.
    private var failed: Set<URL> = []
    /// Icon addresses that gave no answer twice, and when each may be asked
    /// again.
    private var unreachable: [URL: Date] = [:]
    /// A minute: a site that is down isn't asked by every page of it, and
    /// one back up is asked again soon.
    private static let backoff: TimeInterval = 60
    /// Icons with no file on disk, as far as `known` has looked.
    private var absent: Set<String> = []
    /// Each extension's own icon, drawn once per version of it: lists ask
    /// for an address's icon row by row (see `extensionIcon`).
    private var extensionIcons: [String: NSImage] = [:]

    /// More pages than this and the ones seen longest ago are forgotten.
    private static let most = 4000
    /// Declared icons tried for one page, best first; favicon.ico makes six.
    private static let tried = 5

    private static var folder: URL { Store.folder.appendingPathComponent("icons", isDirectory: true) }
    private static var index: URL { folder.appendingPathComponent("pages.json") }
    private static var metaIndex: URL { folder.appendingPathComponent("meta.json") }
    private static let disk = DispatchQueue(label: "Favicons.disk", qos: .utility)
    private nonisolated static let encoder = JSONEncoder()
    private nonisolated static let decoder = JSONDecoder()

    private nonisolated static var session: URLSession {
        ProxyNetwork.kept("favicons") {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForRequest = 8
            config.timeoutIntervalForResource = 15
            config.httpMaximumConnectionsPerHost = 6
            ProxyNetwork.stamp(config)
            return URLSession(configuration: config)
        }
    }

    func forgetAll() {
        try? FileManager.default.removeItem(at: Favicons.folder)
        pages.removeAll()
        shyPages.removeAll()
        validators.removeAll()
        negative.removeAll()
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        for task in decodeFlight.values { task.cancel() }
        decodeFlight.removeAll()
        lookups.removeAll()
        memory.removeAllObjects()
        shyImages.removeAll()
        pendingImages.removeAll()
        dropped.removeAll()
        loaded = true
        missing.removeAll()
        failed.removeAll()
        unreachable.removeAll()
        absent.removeAll()
        if #available(macOS 15.4, *) { ExtensionShims.forgetIcons() }
    }

    func forget(_ url: URL) {
        guard let site = Favicons.site(url) else { return }
        load()
        let page = Favicons.page(url)
        guard let gone = pages[site]?[page] else { return }
        pages[site]?[page] = nil
        if pages[site]?.isEmpty == true { pages[site] = nil }
        invalidateLookups(for: site)
        dropped.formUnion([gone.light, gone.dark].compactMap { $0 })
        save()
    }

    func forgetShy() {
        guard !shyPages.isEmpty else { return }
        for (site, kept) in shyPages {
            invalidateLookups(for: site)
            for page in kept.values { dropped.formUnion([page.light, page.dark].compactMap { $0 }) }
        }
        shyPages.removeAll()
        shyImages.removeAll()
        save()
    }
    private static func file(_ ident: String) -> URL { folder.appendingPathComponent(ident + ".png") }
    /// The SVG a drawing was made from, kept beside it until it goes.
    private static func svg(_ ident: String) -> URL { folder.appendingPathComponent(ident + ".svg") }

    /// Whether the chrome is dark right now. A site that declares an icon
    /// for `prefers-color-scheme: dark` is asked for that one, and it is
    /// kept apart from the light one, so switching looks switches icons.
    static var dark: Bool {
        NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }

    /// Which site an address is, for its icon: its host, and its port when
    /// it names one — localhost:3000 and localhost:4321 are two projects,
    /// not one (#413). The port a scheme has anyway doesn't count.
    nonisolated static func site(_ url: URL) -> String? {
        guard let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        let scheme = url.scheme?.lowercased()
        guard let port = url.port, !(scheme == "http" && port == 80), !(scheme == "https" && port == 443) else { return host }
        return "\(host):\(port)"
    }

    /// Which page of its site an address is: its path. The query and the
    /// fragment are left off: neither changes what a page declares, and a
    /// query can carry a token, a reset link or a search, which the index
    /// is no place for.
    nonisolated static func page(_ url: URL) -> String {
        let path = url.path(percentEncoded: true)
        return path.isEmpty ? "/" : path
    }

    private static func segments(_ page: String) -> [Substring] { page.split(separator: "/") }

    /// The name an icon is kept under: its own address, with the look an SVG
    /// is drawn in, so pages that point at the same file share one copy.
    private static func ident(_ icon: URL) -> String { ident(icon.absoluteString) }

    private static func ident(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        lookups.removeAll()
        if let metaData = try? Data(contentsOf: Favicons.metaIndex),
           let meta = try? Favicons.decoder.decode(Meta.self, from: metaData) {
            let cutoff = Date().timeIntervalSince1970 - Self.negativeTTL
            validators = meta.validators
            negative = meta.negative.filter { $0.value >= cutoff }
        }
        if let data = try? Data(contentsOf: Favicons.index),
           let kept = try? Favicons.decoder.decode([String: [String: Page]].self, from: data) {
            pages = kept
            // An index with queries in its keys: each folded into its path.
            var folded = false
            for (site, kept) in pages {
                for (key, page) in kept {
                    guard let mark = key.firstIndex(of: "?") else { continue }
                    let path = String(key[..<mark]), there = pages[site]?[path]
                    pages[site]?[key] = nil
                    pages[site]?[path] = there.flatMap { $0.seen > page.seen ? $0 : nil } ?? page
                    dropped.formUnion([page.light, page.dark, there?.light, there?.dark].compactMap { $0 })
                    folded = true
                }
            }
            if folded { save() }
            return
        }
        // Icons kept site by site, from before pages were: each stands for
        // its whole site until a page of it says otherwise.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Favicons.folder.path)) ?? []
        for name in names where name.hasSuffix(".png") {
            let ident = String(name.dropLast(4))
            guard !(ident.count == 32 && ident.allSatisfy(\.isHexDigit)) else { continue }
            let dark = ident.hasSuffix("@dark")
            let site = dark ? String(ident.dropLast(5)) : ident
            var page = pages[site]?["/"] ?? Page(seen: 0)
            if dark { page.dark = ident } else { page.light = ident }
            pages[site, default: [:]]["/"] = page
        }
        if !pages.isEmpty { save() }
    }

    /// Written a moment later, so a burst of pages loading is one write.
    private func save() {
        guard !saving else { return }
        saving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            write(now: false)
        }
    }

    /// Quitting: the write still waiting out `save`'s pause, made before the
    /// process ends rather than never.
    func flush() { write(now: true) }

    private func write(now: Bool) {
        guard saving else { return }
        saving = false
        let gone = prune().flatMap { [Favicons.file($0), Favicons.svg($0)] }
        let snapshot = pages
        let metaSnapshot = Meta(validators: validators, negative: negative)
        let folder = Favicons.folder, index = Favicons.index, metaIndex = Favicons.metaIndex
        let put: @Sendable () -> Void = {
            guard let data = try? Favicons.encoder.encode(snapshot) else { return }
            if access(folder.path, F_OK) != 0 {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try? data.write(to: index, options: .atomic)
            if let metaData = try? Favicons.encoder.encode(metaSnapshot) {
                try? metaData.write(to: metaIndex, options: .atomic)
            }
            for file in gone { try? FileManager.default.removeItem(at: file) }
        }
        if now { Favicons.disk.sync(execute: put) } else { Favicons.disk.async(execute: put) }
    }

    private func prune() -> Set<String> {
        let cutoff = Date().timeIntervalSince1970 - Self.negativeTTL
        negative = negative.filter { $0.value >= cutoff }
        if negative.count > Self.negativeLimit {
            let sorted = negative.sorted { $0.value > $1.value }
            negative = Dictionary(uniqueKeysWithValues: sorted.prefix(Self.negativeLimit).map { ($0.key, $0.value) })
        }
        let count = pages.values.reduce(0) { $0 + $1.count }
        if count > Favicons.most {
            var all: [(site: String, path: String, page: Page)] = []
            all.reserveCapacity(count)
            for (site, kept) in pages { for (path, page) in kept { all.append((site, path, page)) } }
            all.sort { $0.page.seen < $1.page.seen }
            for old in all.prefix(count - Favicons.most * 3 / 4) {
                pages[old.site]?[old.path] = nil
                if pages[old.site]?.isEmpty == true { pages[old.site] = nil }
                invalidateLookups(for: old.site)
                dropped.formUnion([old.page.light, old.page.dark].compactMap { $0 })
            }
        }
        guard !dropped.isEmpty else { return [] }
        var worn = Set<String>()
        for kept in [pages, shyPages] {
            for site in kept.values { for page in site.values { worn.formUnion([page.light, page.dark].compactMap { $0 }) } }
        }
        let gone = dropped.subtracting(worn)
        dropped.removeAll()
        for ident in gone {
            memory.removeObject(forKey: ident as NSString)
            shyImages[ident] = nil
            validators.removeValue(forKey: ident)
            absent.insert(ident)
        }
        return gone
    }

    /// The icon an address wears, from what is already known, and nothing
    /// fetched: the one its page declared, or failing that the one the
    /// nearest page of the same site did, so a page never opened still has
    /// its site's. In the dark, the dark variant when there is one. A
    /// private tab (`shy`) also sees what its own pages wore; nothing else
    /// does.
    func cached(for url: URL?, shy: Bool = false) -> NSImage? {
        guard let url else { return nil }
        if let icon = extensionIcon(for: url) { return icon }
        guard let site = Favicons.site(url) else { return nil }
        return lookup(site, page: Favicons.page(url), shy: shy)
    }

    /// An extension's own page wears the extension's icon, as it does in
    /// Chrome. It can't be fetched the way a site's is (`fetch` only goes to
    /// http and https), so without this the tab showed the first letter of
    /// the extension's id, which says nothing about it.
    func extensionIcon(for url: URL) -> NSImage? {
        guard #available(macOS 15.4, *),
              let scheme = url.scheme?.lowercased(),
              [Extensions.scheme, Extensions.formerScheme].contains(scheme),
              let id = url.host()?.lowercased(),
              let package = Extensions.front.contexts[id]?.webExtension
        else { return nil }
        // Per version: an update can bring a new icon.
        let key = id + " " + (package.version ?? "")
        if let known = extensionIcons[key] { return known }
        guard let icon = package.icon(for: CGSize(width: 32, height: 32)) else { return nil }
        extensionIcons[key] = icon
        return icon
    }

    /// A site's icon, when there is no page to go by: the one its most
    /// recently seen page wore.
    func cached(_ site: String) -> NSImage? { lookup(site.lowercased(), page: nil, shy: false) }

    private func lookup(_ site: String, page: String?, shy: Bool) -> NSImage? {
        load()
        let dark = Favicons.dark
        let key = LookupKey(dark: dark, shy: shy, page: page)
        if let known = lookups[site]?[key] {
            if let image = known.image { return image }
            if known.missing { return nil }
        }
        let other = site.hasPrefix("www.") ? String(site.dropFirst(4)) : "www." + site
        let found = nearest(site, page: page, shy: shy, dark: dark) ?? nearest(other, page: page, shy: shy, dark: dark)
        lookups[site, default: [:]][key] = Lookup(found)
        return found
    }

    private func nearest(_ site: String, page: String?, shy: Bool, dark: Bool) -> NSImage? {
        let kept = shy ? (pages[site] ?? [:]).merging(shyPages[site] ?? [:]) { _, shy in shy } : pages[site] ?? [:]
        if let page, let exact = kept[page], let hit = image(exact, dark: dark) { return hit }
        guard !kept.isEmpty else { return nil }
        guard let page else {
            for candidate in kept.values.sorted(by: { $0.seen > $1.seen }) {
                if let hit = image(candidate, dark: dark) { return hit }
            }
            return nil
        }
        // The page sharing the most of this one's path first: another page of
        // the same app, before anything else on its host.
        let mine = Favicons.segments(page)
        func shared(_ other: String) -> Int {
            zip(mine, Favicons.segments(other)).prefix { $0.0 == $0.1 }.count
        }
        let scored: [(shared: Int, root: Bool, page: Page)] = kept.map { (shared($0.key), $0.key == "/", $0.value) }
        // A host whose pages don't agree on one icon is several apps, and a
        // page of another one is no guide: the letter is truer than a guess.
        let agreed = Set(kept.values.compactMap { dark ? $0.dark ?? $0.light : $0.light ?? $0.dark }).count <= 1
        for candidate in scored.sorted(by: { $0.shared != $1.shared ? $0.shared > $1.shared : $0.page.seen > $1.page.seen }) {
            guard candidate.shared > 0 || candidate.root || agreed else { continue }
            if let hit = image(candidate.page, dark: dark) { return hit }
        }
        return nil
    }

    private func image(_ page: Page, dark: Bool) -> NSImage? {
        if dark, let ident = page.dark, let hit = known(ident) { return hit }
        return page.light.flatMap(known)
    }

    private func known(_ ident: String) -> NSImage? {
        if let hit = memory.object(forKey: ident as NSString) { return hit }
        if let data = shyImages[ident] ?? pendingImages[ident], let image = NSImage(data: data) {
            remember(image, as: ident)
            return image
        }
        // An icon with no file on disk is looked for there once, not on every
        // line of every list that shows it: the History panel asked for two
        // thousand of them each time it drew. One that arrives later goes
        // into `memory`, which is asked first.
        if absent.contains(ident) { return nil }
        guard let image = NSImage(contentsOf: Favicons.file(ident)) else {
            absent.insert(ident)
            return nil
        }
        remember(image, as: ident)
        return image
    }

    private func remember(_ image: NSImage, as ident: String) {
        // From the file's own pixel size: asking for a CGImage here would
        // decode every icon on the main thread as it comes in.
        let pixels = image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0
        let cost = pixels > 0 ? pixels * 4 : 128 * 128 * 8
        memory.setObject(image, forKey: ident as NSString, cost: cost)
    }

    private static func fresh(_ ident: String) -> Bool {
        var st = stat()
        guard stat(file(ident).path, &st) == 0 else { return false }
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return Date().timeIntervalSince1970 - mtime < 7 * 86_400
    }

    /// The look changed: every tab puts on the icon that goes with it, and
    /// asks again for one where the site may have a variant not yet seen.
    func relook(_ tabs: [Tab]) {
        missing = []
        let now = Date().timeIntervalSince1970
        failed = failed.filter { candidate in
            guard let stamp = negative[Favicons.ident(candidate)] else { return false }
            return now - stamp < Self.negativeTTL
        }
        for tab in tabs {
            guard let url = tab.address else { continue }
            // One its own page drew stays: it is that page's to change.
            if tab.keepsLiveIcon() { continue }
            // One not kept for this look yet: the page's own in the other
            // stays on until it comes. Another page's would be a guess.
            let page = Favicons.page(url)
            let own = Favicons.site(url).flatMap { (tab.shy ? shyPages[$0]?[page] : nil) ?? pages[$0]?[page] }
            tab.icon = cached(for: url, shy: tab.shy) ?? own.flatMap { image($0, dark: !Favicons.dark) }
            // A page still on its way is asked when it finishes loading:
            // asked now, it answers from the document before it, or from
            // nothing yet, and is set down as having no icon.
            if !tab.loading { fetch(for: tab) }
        }
    }

    /// An icon from somewhere else — another browser's cache, at import —
    /// kept for the whole site, unless the site already has one here.
    func adopt(_ data: Data, for host: String) async {
        let site = host.lowercased()
        guard cached(site) == nil, let (image, png) = await Favicons.square(data) else { return }
        let ident = Favicons.ident("adopted:" + site)
        remember(image, as: ident)
        absent.remove(ident)
        keep(png, for: ident)
        if pages[site]?["/"] == nil {
            pages[site, default: [:]]["/"] = Page(light: ident, seen: 0)
            invalidateLookups(for: site)
        }
        save()
        arrived?(site)
        arrivals.tell()
    }

    /// Asks the page which icon it wants to be known by, fetches it, and keeps
    /// it. Nothing happens if this page's icon is on disk and fresh — unless
    /// the page has just changed its icon (`changed`), which is asked again.
    ///
    /// What the page shows is kept under the look it was asked in: a page
    /// follows Search's light or dark look, and a site that swaps its icon
    /// with it from script (GitHub), rather than declaring both, would
    /// otherwise have one look's icon overwrite the other's (#423).
    ///
    /// `early`: the document is in but the page is still loading. Only an icon
    /// the page names is asked for; with none yet, nothing is concluded.
    func fetch(for tab: Tab, changed: Bool = false, early: Bool = false) {
        // An extension's page has nothing to fetch, and its extension may
        // only have finished loading after the tab took its icon from the
        // cache (a tab brought back at launch).
        if let url = tab.address, let icon = extensionIcon(for: url) {
            if tab.icon !== icon { tab.icon = icon }
            return
        }
        guard let url = tab.address, let site = Favicons.site(url),
              url.scheme?.hasPrefix("http") == true
        else { return }
        load()

        let page = Favicons.page(url)
        let dark = Favicons.dark
        // Wearing what its own page drew: that stays until the page changes it.
        if !changed, tab.keepsLiveIcon() { return }
        // Fresh and right for this look: nothing to do.
        if !changed, let kept = (tab.shy ? shyPages[site]?[page] : nil) ?? pages[site]?[page], kept.seen > 0,
           let ident = dark ? kept.dark : kept.light, Favicons.fresh(ident), let known = known(ident) {
            tab.icon = known
            return
        }
        // A change is asked for by its own tab: two tabs of one page, each
        // drawing its own count, are two questions, not one.
        let live = changed ? tab : nil
        let busyKey = Favicons.busyKey(site: site, page: page, live: live)
        guard !busy.contains(busyKey), changed || !missing.contains(busyKey) else { return }
        busy.insert(busyKey)

        let shy = tab.shy
        let store = tab.store
        tab.web.evaluateJavaScript(Favicons.probe) { [weak self, weak live, weak tab] answer, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Navigation can replace the document before WebKit runs the probe.
                let result = answer as? [String: Any]
                let documentURL = (result?["url"] as? String).flatMap { URL(string: $0) }
                guard error != nil || documentURL == url else {
                    self.busy.remove(busyKey)
                    return
                }
                // A failed probe can still fall back to the requested site's favicon.ico.
                let declared = (result?["icons"] as? [[String: String]]) ?? []
                if early, declared.isEmpty {
                    self.busy.remove(busyKey)
                    // The page may have finished meanwhile, and its own ask
                    // been turned away as this one was under way.
                    if let tab, !tab.loading { self.fetch(for: tab) }
                    return
                }
                let candidates = Favicons.rank(declared, page: url, dark: dark)
                Task { await self.download(candidates, site: site, page: page, dark: dark, shy: shy, store: store, live: live) }
            }
        }
    }

    /// A site's favicon.ico, asked for once, for a new tab's tile added by
    /// its address (HomeTiles.swift): nothing when an icon is known for it
    /// already, or it was asked this session and had none. Never for a
    /// private tab, and never because a new tab opened.
    func fetchOnce(for url: URL) {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), cached(for: url) == nil,
              let site = Favicons.site(url),
              let root = URL(string: "/favicon.ico", relativeTo: url)?.absoluteURL
        else { return }
        load()
        let busyKey = site + "/"
        guard !busy.contains(busyKey), !missing.contains(busyKey) else { return }
        busy.insert(busyKey)
        fetchesForTiles += 1
        Task { await download([root], site: site, page: "/", dark: Favicons.dark, shy: false) }
    }

    /// How many `fetchOnce` has started, for the bench.
    private(set) var fetchesForTiles = 0

    private enum Scheme { case any, light, dark }

    /// What a `media` attribute says about the scheme, if anything.
    private static func media(_ value: String?) -> Scheme {
        let text = (value ?? "").lowercased()
        if text.contains("prefers-color-scheme") {
            if text.contains("dark") { return .dark }
            if text.contains("light") { return .light }
        }
        return .any
    }

    /// `live`: the tab whose page changed its icon, which alone wears what
    /// comes (see Tab.liveIcon).
    /// `store`: the page's, whose way it goes; none for a new tab's tile.
    private func isNegativeCached(_ url: URL) -> Bool {
        let key = Favicons.ident(url)
        guard let stamp = negative[key] else { return false }
        if Date().timeIntervalSince1970 - stamp < Self.negativeTTL { return true }
        negative.removeValue(forKey: key)
        return false
    }

    private func recordNegative(_ url: URL) {
        let key = Favicons.ident(url)
        negative[key] = Date().timeIntervalSince1970
        save()
    }

    private func touchFile(_ ident: String, svg: Bool) {
        let pngURL = Favicons.file(ident)
        let svgURL = svg ? Favicons.svg(ident) : nil
        let now = Date()
        Favicons.disk.async {
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: pngURL.path)
            if let svgURL, access(svgURL.path, F_OK) == 0 {
                try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: svgURL.path)
            }
        }
    }

    private func coalescedRead(_ candidate: URL, shy: Bool, validator: Validator?, session: URLSession) async -> FlightResult {
        let key = FlightKey(url: candidate, shy: shy)
        if let existing = inFlight[key] {
            return await existing.value
        }
        let task = Task<FlightResult, Never> {
            if let pair = try? await Favicons.readIcon(candidate, session: session, validator: validator) {
                return .response(pair.0, pair.1)
            }
            return .unreachable
        }
        inFlight[key] = task
        let outcome = await task.value
        if inFlight[key] == task { inFlight[key] = nil }
        return outcome
    }

    private func resolveCandidate(
        _ candidate: URL,
        dark: Bool,
        shy: Bool,
        session: URLSession
    ) async -> CandidateOutcome {
        let plain = Favicons.ident(candidate)
        let drawn = Favicons.ident(candidate.absoluteString + (dark ? " dark" : " light"))
        let other = Favicons.ident(candidate.absoluteString + (dark ? " light" : " dark"))
        if !shy, let ident = [drawn, plain].first(where: Favicons.fresh), let image = known(ident) {
            return .ready(ident: ident, image: image)
        }
        let decodeKey = DecodeKey(url: candidate, dark: dark, shy: shy)
        if let existing = decodeFlight[decodeKey] {
            return await existing.value
        }
        let task = Task<CandidateOutcome, Never> { @MainActor in
            var kept: Data?
            if !shy, Favicons.fresh(other) {
                let svgURL = Favicons.svg(other)
                kept = await Task.detached(priority: .utility) { try? Data(contentsOf: svgURL) }.value
            }
            let staleIdent: String? = !shy ? [drawn, plain].first(where: { access(Favicons.file($0).path, F_OK) == 0 }) : nil
            let activeValidator: Validator? = (!shy && kept == nil && staleIdent != nil) ? validators[plain] : nil
            var answer: (Data, URLResponse)?
            if let kept {
                answer = (kept, URLResponse(url: candidate, mimeType: "image/svg+xml", expectedContentLength: kept.count, textEncodingName: nil))
            } else {
                let result = await coalescedRead(candidate, shy: shy, validator: activeValidator, session: session)
                switch result {
                case .unreachable:
                    return .unreachable
                case .response(let data, let response):
                    if let http = response as? HTTPURLResponse, http.statusCode == 304, !shy, let staleIdent {
                        touchFile(staleIdent, svg: staleIdent == drawn)
                        let newEtag = http.value(forHTTPHeaderField: "ETag") ?? activeValidator?.etag
                        let newLM = http.value(forHTTPHeaderField: "Last-Modified") ?? activeValidator?.lastModified
                        if newEtag != nil || newLM != nil {
                            validators[plain] = Validator(etag: newEtag, lastModified: newLM)
                            save()
                        }
                        if let image = known(staleIdent) {
                            return .ready(ident: staleIdent, image: image)
                        }
                        let retry = await coalescedRead(candidate, shy: shy, validator: nil, session: session)
                        if case .response(let retryData, let retryResp) = retry {
                            answer = (retryData, retryResp)
                        } else {
                            return .unreachable
                        }
                    } else {
                        answer = (data, response)
                    }
                }
            }
            guard let (data, response) = answer else {
                return .unreachable
            }
            let status = (response as? HTTPURLResponse)?.statusCode
            guard status.map({ (200..<300).contains($0) }) ?? true,
                  data.count > 60, data.count < 2_000_000
            else {
                failed.insert(candidate)
                if !shy, let status, status == 404 || status == 410 {
                    recordNegative(candidate)
                }
                return .failed(status: status)
            }
            var decoded = await Favicons.square(data)
            var ident = plain
            if decoded == nil, SVGIcons.looksLikeSVG(data, response: response),
               let png = await (dark ? SVGIcons.dark : SVGIcons.light).png(from: data) {
                decoded = await Favicons.square(png)
                ident = drawn
            }
            guard let (image, png) = decoded else {
                failed.insert(candidate)
                return .failed(status: status)
            }
            remember(image, as: ident)
            absent.remove(ident)
            let sent = ident == drawn && kept == nil
            if shy {
                shyImages[ident] = png
            } else {
                keep(png, for: ident, svg: sent ? data : nil)
                if let http = response as? HTTPURLResponse {
                    let etag = http.value(forHTTPHeaderField: "ETag")
                    let lastModified = http.value(forHTTPHeaderField: "Last-Modified")
                    if etag != nil || lastModified != nil {
                        validators[plain] = Validator(etag: etag, lastModified: lastModified)
                    }
                }
                negative.removeValue(forKey: plain)
            }
            return .ready(ident: ident, image: image)
        }
        decodeFlight[decodeKey] = task
        let outcome = await task.value
        if decodeFlight[decodeKey] == task { decodeFlight[decodeKey] = nil }
        return outcome
    }

    private func resolvePairHedged(
        _ first: URL,
        _ second: URL,
        dark: Bool,
        shy: Bool,
        session: URLSession
    ) async -> (winner: (String, NSImage)?, unanswered: [URL]) {
        let firstTask = Task { @MainActor in
            await self.resolveCandidate(first, dark: dark, shy: shy, session: session)
        }
        let earlyOutcome: CandidateOutcome? = await withCheckedContinuation { continuation in
            var settled = false
            let timerTask = Task { @MainActor in
                try? await Task.sleep(for: Favicons.hedgeDelay)
                guard !Task.isCancelled, !settled else { return }
                settled = true
                continuation.resume(returning: nil)
            }
            Task { @MainActor in
                let outcome = await firstTask.value
                guard !settled else { return }
                settled = true
                timerTask.cancel()
                continuation.resume(returning: outcome)
            }
        }
        if let firstOutcome = earlyOutcome {
            if case .ready(let ident, let image) = firstOutcome {
                return ((ident, image), [])
            }
            var unanswered: [URL] = []
            if case .unreachable = firstOutcome { unanswered.append(first) }
            let secondOutcome = await resolveCandidate(second, dark: dark, shy: shy, session: session)
            if case .ready(let ident, let image) = secondOutcome {
                return ((ident, image), [])
            }
            if case .unreachable = secondOutcome { unanswered.append(second) }
            return (nil, unanswered)
        }
        let secondTask = Task { @MainActor in
            await self.resolveCandidate(second, dark: dark, shy: shy, session: session)
        }
        return await withCheckedContinuation { continuation in
            var settled = false
            var completed = 0
            var unanswered: [URL] = []
            func handle(_ url: URL, _ outcome: CandidateOutcome) {
                guard !settled else { return }
                if case .ready(let ident, let image) = outcome {
                    settled = true
                    continuation.resume(returning: ((ident, image), []))
                    return
                }
                if case .unreachable = outcome {
                    unanswered.append(url)
                }
                completed += 1
                if completed == 2 {
                    settled = true
                    continuation.resume(returning: (nil, unanswered))
                }
            }
            Task { @MainActor in handle(first, await firstTask.value) }
            Task { @MainActor in handle(second, await secondTask.value) }
        }
    }

    func download(
        _ candidates: [URL],
        site: String,
        page: String,
        dark: Bool,
        shy: Bool,
        store: WKWebsiteDataStore? = nil,
        again: Bool = true,
        live: Tab? = nil
    ) async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        if let store {
            ProxyNetwork.stamp(configuration, like: store)
        } else {
            ProxyNetwork.stamp(configuration, for: Browsers.front?.profileID ?? Profile.personalID)
        }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        await download(candidates, site: site, page: page, dark: dark, shy: shy,
                       again: again, changed: live != nil, session: session, live: live)
    }

    func download(
        _ candidates: [URL],
        site: String,
        page: String,
        dark: Bool,
        shy: Bool,
        again: Bool,
        changed: Bool,
        session: URLSession,
        live: Tab? = nil
    ) async {
        let busyKey = Favicons.busyKey(site: site, page: page, live: live)
        defer { busy.remove(busyKey) }
        var eligible: [URL] = []
        let now = Date()
        for candidate in candidates {
            if !changed, failed.contains(candidate) { continue }
            if !shy, !changed, isNegativeCached(candidate) { continue }
            if let until = unreachable[candidate], until > now { continue }
            eligible.append(candidate)
        }
        var unanswered: [URL] = []
        var asked = false
        var startIndex = 0
        if let first = eligible.first, !shy {
            let plain = Favicons.ident(first)
            let drawn = Favicons.ident(first.absoluteString + (dark ? " dark" : " light"))
            if let ident = [drawn, plain].first(where: Favicons.fresh), let image = known(ident) {
                wear(ident, image, site: site, page: page, dark: dark, shy: shy, live: live)
                return
            }
        }
        if eligible.count >= 2 {
            asked = true
            let hedged = await resolvePairHedged(eligible[0], eligible[1], dark: dark, shy: shy, session: session)
            if let winner = hedged.winner {
                wear(winner.0, winner.1, site: site, page: page, dark: dark, shy: shy, live: live)
                return
            }
            unanswered.append(contentsOf: hedged.unanswered)
            startIndex = 2
        }
        for candidate in eligible.dropFirst(startIndex) {
            asked = true
            switch await resolveCandidate(candidate, dark: dark, shy: shy, session: session) {
            case .ready(let ident, let image):
                wear(ident, image, site: site, page: page, dark: dark, shy: shy, live: live)
                return
            case .unreachable:
                unanswered.append(candidate)
            case .failed:
                continue
            }
        }
        if !unanswered.isEmpty {
            if again {
                try? await Task.sleep(for: .seconds(3))
                await download(candidates, site: site, page: page, dark: dark, shy: shy, again: false, changed: changed, session: session, live: live)
            } else {
                for candidate in unanswered { unreachable[candidate] = Date() + Favicons.backoff }
            }
            return
        }
        guard asked else { return }
        missing.insert(busyKey)
    }

    nonisolated static func readIcon(_ url: URL, session: URLSession) async throws -> (Data, URLResponse) {
        try await readIcon(url, session: session, validator: nil)
    }

    private nonisolated static func readIcon(_ url: URL, session: URLSession, validator: Validator?) async throws -> (Data, URLResponse) {
        if url.scheme?.lowercased() == "data" {
            let (data, mime) = try decodeDataURI(url)
            let response = URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil)
            if data.count >= 2_000_000 { return (Data(), response) }
            return (data, response)
        }
        let reader = FaviconDataReader(limit: 2_000_000)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.httpShouldHandleCookies = false
                if let etag = validator?.etag, !etag.isEmpty {
                    request.setValue(etag, forHTTPHeaderField: "If-None-Match")
                }
                if let lastModified = validator?.lastModified, !lastModified.isEmpty {
                    request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
                }
                let task = session.dataTask(with: request)
                reader.start(task: task, continuation: continuation)
            }
        } onCancel: {
            reader.cancel()
        }
    }

    private nonisolated static func decodeDataURI(_ url: URL) throws -> (Data, String) {
        let raw = url.absoluteString
        guard raw.lowercased().hasPrefix("data:"), let comma = raw.firstIndex(of: ",") else {
            throw URLError(.badURL)
        }
        let meta = raw[raw.index(raw.startIndex, offsetBy: 5)..<comma]
        let body = String(raw[raw.index(after: comma)...])
        var parts = meta.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let isBase64 = parts.last?.lowercased() == "base64"
        if isBase64 { parts.removeLast() }
        let mime = parts.first.flatMap { $0.contains("/") && !$0.contains("=") ? $0 : nil } ?? "text/plain"
        let bytes: Data? = isBase64
            ? Data(base64Encoded: (body.removingPercentEncoding ?? body).filter { !$0.isWhitespace })
            : (body.removingPercentEncoding ?? body).data(using: .utf8)
        guard let bytes else { throw URLError(.badURL) }
        return (bytes, mime)
    }

    /// What is being fetched: a site's page, or, for a page that changed its
    /// icon, that page in that tab.
    private static func busyKey(site: String, page: String, live: Tab?) -> String {
        site + page + (live.map { " " + $0.id.uuidString } ?? "")
    }

    private func wear(_ ident: String, _ image: NSImage, site: String, page: String, dark: Bool, shy: Bool,
                      live: Tab? = nil) {
        // One that stood for the whole site goes once a page says otherwise.
        let before = (shy ? shyPages : pages)[site]?[page]
        var kept = before.flatMap { $0.seen > 0 ? $0 : nil } ?? Page(seen: 0)
        if dark { kept.dark = ident } else { kept.light = ident }
        kept.seen = Date().timeIntervalSince1970
        if shy {
            shyPages[site, default: [:]][page] = kept
            invalidateLookups(for: site)
        } else {
            pages[site, default: [:]][page] = kept
            invalidateLookups(for: site)
            if let before {
                dropped.formUnion(Set([before.light, before.dark].compactMap { $0 }).subtracting([kept.light, kept.dark].compactMap { $0 }))
            }
            save()
        }
        // A page's own change is its tab's: still kept for the page, as the
        // icon a tab arriving there starts with, but put on no other tab, or
        // one account's count went on every profile's pin (#2211).
        if let live {
            live.liveIcon = (site, page, image)
            if live.icon !== image { live.icon = image }
            return
        }
        arrived?(site)
        arrivals.tell()
    }

    private nonisolated static let kinds: Set<String> = [
        "public.png", "com.microsoft.ico", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp", "com.microsoft.bmp",
    ]

    private static func square(_ data: Data) async -> (image: NSImage, png: Data)? {
        let rendered: (cg: CGImage, png: Data)? = await Task.detached(priority: .utility) {
            guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let kind = CGImageSourceGetType(source) as String?, Favicons.kinds.contains(kind)
            else { return nil }
            var best = 0, bestSide = 0
            for index in 0..<min(CGImageSourceGetCount(source), 32) {
                let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
                let w = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
                let h = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
                guard w > 0, h > 0, w <= 4096, h <= 4096 else { continue }
                let side = max(w, h)
                if bestSide == 0 || (side >= 64 && (bestSide < 64 || side < bestSide)) || (bestSide < 64 && side > bestSide) {
                    best = index
                    bestSide = side
                }
            }
            guard bestSide > 0,
                  let decoded = CGImageSourceCreateThumbnailAtIndex(source, best, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceThumbnailMaxPixelSize: 128,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                  ] as CFDictionary)
            else { return nil }
            let side = 64
            let space = CGColorSpaceCreateDeviceRGB()
            guard let ctx = CGContext(
                data: nil,
                width: side,
                height: side,
                bitsPerComponent: 8,
                bytesPerRow: side * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .high
            let dw = CGFloat(decoded.width)
            let dh = CGFloat(decoded.height)
            let s = CGFloat(side)
            let scale = min(s / dw, s / dh)
            let w = dw * scale
            let h = dh * scale
            ctx.draw(decoded, in: CGRect(x: (s - w) / 2, y: (s - h) / 2, width: w, height: h))
            guard let cg = ctx.makeImage() else { return nil }
            let encoded = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, cg, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return (cg, encoded as Data)
        }.value
        guard let rendered else { return nil }
        return (NSImage(cgImage: rendered.cg, size: NSSize(width: 64, height: 64)), rendered.png)
    }

    private func keep(_ png: Data, for ident: String, svg: Data? = nil) {
        let file = Favicons.file(ident), source = Favicons.svg(ident)
        let dir = Favicons.folder
        pendingImages[ident] = png
        Favicons.disk.async { [weak self] in
            if access(dir.path, F_OK) != 0 {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try? png.write(to: file, options: .atomic)
            if let svg { try? svg.write(to: source, options: .atomic) }
            DispatchQueue.main.async { [weak self] in
                if self?.pendingImages[ident] == png { self?.pendingImages[ident] = nil }
            }
        }
    }

    /// Best first. A crisp icon around 32–64 pixels is what a tab wants; the
    /// touch icon is a fine second; the file at the root is the fallback every
    /// site has had since 1999.
    private static func rank(_ declared: [[String: String]], page: URL, dark: Bool) -> [URL] {
        var scored: [(URL, Int)] = []
        for entry in declared {
            // An icon written into the page itself, as data: (an emoji in an
            // SVG, often) is read the same way, up to a size.
            guard let href = entry["href"],
                  let url = href.lowercased().hasPrefix("data:") ? inline(href)
                      : URL(string: href, relativeTo: page)?.absoluteURL,
                  url.scheme?.hasPrefix("http") == true || url.scheme == "data"
            else { continue }
            let rel = entry["rel"] ?? ""
            let sizes = entry["sizes"] ?? ""
            let type = entry["type"] ?? ""
            // An icon meant for the other scheme is the last resort; one
            // meant for this scheme comes first whatever its size.
            let scheme = media(entry["media"])
            if scheme == (dark ? .light : .dark) { continue }
            var score = 25
            if rel.contains("apple-touch") { score = 40 }
            if let px = sizes.split(separator: " ").compactMap({ Int($0.split(separator: "x").first ?? "") }).max() {
                switch px {
                case ..<24: score = 10
                case 24..<48: score = 45
                case 48..<128: score = 50
                case 128..<260: score = 42
                default: score = 20
                }
            }
            if sizes == "any" || type.contains("svg") || url.pathExtension.lowercased() == "svg" { score = 35 }
            if scheme != .any { score += 40 }
            scored.append((url, score))
        }
        var list = Array(scored.sorted { $0.1 > $1.1 }.map(\.0).prefix(Favicons.tried))
        // The same site's root, its port included.
        if page.host() != nil, let root = URL(string: "/favicon.ico", relativeTo: page)?.absoluteURL {
            list.append(root)
        }
        // The same address twice is a wasted request.
        var seen = Set<String>()
        return list.filter { seen.insert($0.absoluteString).inserted }
    }

    /// A data: address as a page writes it, `<` and spaces left as they
    /// are, made into one Foundation reads: its bytes in base64. Nil past
    /// the size an SVG icon may be.
    private static func inline(_ href: String) -> URL? {
        guard href.utf8.count <= SVGIcons.limit * 3, let comma = href.firstIndex(of: ",") else { return nil }
        let meta = href[href.index(href.startIndex, offsetBy: 5)..<comma]
        let body = String(href[href.index(after: comma)...])
        var parts = meta.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        let base64 = parts.last?.lowercased() == "base64"
        if base64 { parts.removeLast() }
        let bytes: Data? = base64
            ? Data(base64Encoded: (body.removingPercentEncoding ?? body).filter { !$0.isWhitespace })
            : (body.removingPercentEncoding ?? body).data(using: .utf8)
        guard let bytes, bytes.count <= SVGIcons.limit else { return nil }
        let type = parts.first.flatMap { $0.contains("/") && !$0.contains("=") ? $0 : nil } ?? "text/plain"
        guard type.allSatisfy({ $0.isLetter || $0.isNumber || "+-./".contains($0) }) else { return nil }
        return URL(string: "data:\(type);base64,\(bytes.base64EncodedString())")
    }

    private static let probe = """
    (function () {
      var out = [];
      var links = document.querySelectorAll('link[rel]');
      for (var i = 0; i < links.length; i++) {
        var l = links[i];
        var rel = (l.getAttribute('rel') || '').toLowerCase();
        if (rel.indexOf('icon') < 0) continue;
        out.push({
          href: l.href,
          rel: rel,
          sizes: (l.getAttribute('sizes') || '').toLowerCase(),
          type: (l.getAttribute('type') || '').toLowerCase(),
          media: (l.getAttribute('media') || '').toLowerCase()
        });
      }
      return { url: document.URL, icons: out };
    })();
    """
}

private final class FaviconDataReader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var response: URLResponse?
    private var buffer = Data()
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var finished = false
    private var cancelled = false
    private var retainSelf: FaviconDataReader?

    init(limit: Int) {
        self.limit = limit
    }

    func start(task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) {
        lock.lock()
        if cancelled {
            finished = true
            lock.unlock()
            task.cancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.continuation = continuation
        self.retainSelf = self
        lock.unlock()
        task.delegate = self
        task.resume()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let currentTask = task
        let cont = takeContinuationLocked()
        lock.unlock()
        currentTask?.cancel()
        cont?.resume(throwing: CancellationError())
    }

    private func takeContinuationLocked() -> CheckedContinuation<(Data, URLResponse), Error>? {
        guard !finished else { return nil }
        finished = true
        let cont = continuation
        continuation = nil
        task = nil
        retainSelf = nil
        return cont
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        self.response = response
        if let http = response as? HTTPURLResponse, http.statusCode == 304 {
            let cont = takeContinuationLocked()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: (Data(), response))
            return
        }
        if response.expectedContentLength >= limit {
            let cont = takeContinuationLocked()
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: (Data(), response))
            return
        }
        if response.expectedContentLength > 0 {
            buffer.reserveCapacity(Int(response.expectedContentLength))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            dataTask.cancel()
            return
        }
        if buffer.count + data.count >= limit {
            let resp = response ?? dataTask.response ?? URLResponse()
            let cont = takeContinuationLocked()
            lock.unlock()
            dataTask.cancel()
            cont?.resume(returning: (Data(), resp))
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        let cont = takeContinuationLocked()
        let body = buffer
        let resp = response ?? task.response
        lock.unlock()
        guard let cont else { return }
        if let error {
            cont.resume(throwing: error)
        } else if let resp {
            cont.resume(returning: (body, resp))
        } else {
            cont.resume(throwing: URLError(.unknown))
        }
    }
}

/// What stands for a page when there is no room for its title: the site's
/// icon if there is one, and a letter in a faint square until there is.
struct Mark: View {
    @Environment(\.greys) private var greys
    let icon: NSImage?
    let letter: String
    var size: CGFloat = 16
    var dim = false
    /// Full ink for the letter (Settings › Appearance › Tabs › High contrast
    /// text), instead of the soft grey a resting mark usually wears: the
    /// ground's own, as the doors' (see Door), so it still reads on glass.
    var contrast = false
    /// A plate behind an icon that would fade into a pinned square
    /// (IconBackdrop, idea 1454).
    var backdrop = false

    var body: some View {
        Group {
            if let icon, icon.isTemplate {
                // One of Search's own pages (InternalPages.swift): its symbol,
                // in the row's ink, light or dark.
                Image(nsImage: icon)
                    .renderingMode(.template)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(Palette.ink.opacity(0.75))
                    .padding(size * 0.06)
                    .frame(width: size, height: size)
            } else if let icon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                    .background { if backdrop { IconPlate(icon: icon, size: size) } }
            } else {
                Text(letter)
                    .font(.system(size: size * 0.56, weight: .medium))
                    .foregroundStyle(contrast ? Palette.ink : greys.muted)
                    .frame(width: size, height: size)
                    .background(
                        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                            .fill(Palette.ink.opacity(0.06))
                    )
            }
        }
        .opacity(dim ? 0.45 : 1)
        .transition(.opacity)
        .animation(Motion.quick, value: icon == nil)
        .animation(Motion.quick, value: dim)
    }
}

/// Swap the mark for a moon in the same slot while a manual sleep is confirmed.
struct SleepMoon: ViewModifier {
    let visible: Bool
    var size: CGFloat = 11

    func body(content: Content) -> some View {
        content
            .opacity(visible ? 0 : 1)
            .overlay {
                if visible {
                    Image(systemName: "moon")
                        .font(.system(size: size, weight: .medium))
                        .foregroundStyle(Palette.ink)
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(Motion.quick, value: visible)
    }
}

/// A page that changes its icon after it has loaded — GitHub swaps it with
/// its theme, a chat puts a count on it — says so, and the icon is asked for
/// again (see Favicons.fetch). Changes that come close together are taken as
/// one, at most every two seconds; the top page only.
final class IconRelay: NSObject, WKScriptMessageHandler {
    static let name = "officeIcon"

    weak var tab: Tab?

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        MainActor.assumeIsolated {
            guard let tab, tab.built === message.webView else { return }
            Favicons.shared.fetch(for: tab, changed: true)
        }
    }

    static let script = """
    (function () {
      if (window.top !== window || !document.head) return;
      var timer = null, last = 0;
      var icon = function (n) {
        return n && n.nodeType === 1 && n.tagName === 'LINK' && /icon/i.test(n.getAttribute('rel') || '');
      };
      var touched = function (r) {
        if (icon(r.target)) return true;
        for (var i = 0; i < r.addedNodes.length; i++) if (icon(r.addedNodes[i])) return true;
        for (var j = 0; j < r.removedNodes.length; j++) if (icon(r.removedNodes[j])) return true;
        return false;
      };
      new MutationObserver(function (records) {
        if (!records.some(touched)) return;
        clearTimeout(timer);
        timer = setTimeout(function () {
          last = Date.now();
          try { webkit.messageHandlers.officeIcon.postMessage(1); } catch (e) {}
        }, Math.max(500, 2000 - (Date.now() - last)));
      }).observe(document.head, { childList: true, subtree: true, attributes: true, attributeFilter: ['href', 'rel', 'media'] });
    })();
    """
}

/// SVG icons, drawn where WebKit draws every SVG a page shows: in a web
/// process of its own, sandboxed, out of this one. A site's SVG is put in
/// an <img> there (an SVG as an image runs no script and loads nothing),
/// drawn on a canvas at a tab's size and handed back as a PNG, which only
/// the PNG decoder here then reads. No SVG parser runs in Search's process.
///
/// A small view per look, not in any window, with a store that keeps nothing
/// and page scripts off; each is let go after ten seconds without work, and
/// with it its process. What it draws is kept as the PNGs every icon is.
@MainActor
final class SVGIcons: NSObject, WKNavigationDelegate {
    /// One for each look, since an SVG is drawn in the look of the view it's
    /// in; one view switched between them drew some icons in the other look.
    static let light = SVGIcons(dark: false), dark = SVGIcons(dark: true)

    private let dark: Bool
    private init(dark: Bool) { self.dark = dark }

    /// The largest SVG drawn, in bytes. Icons are a few kilobytes.
    nonisolated static let limit = 256 * 1024
    /// Pixels a side: a tab draws 16 points at 2x, the pins grid larger.
    private static let side = 128
    /// Longer than this, the drawing is given up on, and its process with it.
    private static let patience: TimeInterval = 4

    private var web: WKWebView?
    private var loaded = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var idle: DispatchWorkItem?
    private var running = 0

    /// An SVG by what the server says it is, or by its first bytes.
    nonisolated static func looksLikeSVG(_ data: Data, response: URLResponse?) -> Bool {
        guard data.count <= limit else { return false }
        if response?.mimeType?.lowercased() == "image/svg+xml" { return true }
        let head = String(decoding: data.prefix(1024), as: UTF8.self).lowercased()
        return head.contains("<svg")
    }

    /// The SVG drawn into a square PNG, or nil if it can't be.
    func png(from data: Data) async -> Data? {
        guard data.count <= SVGIcons.limit, let web = await view() else { return nil }
        idle?.cancel()
        running += 1
        defer {
            running -= 1
            letGoLater()
        }
        let source = "data:image/svg+xml;base64," + data.base64EncodedString()
        let prefix = "data:image/png;base64,"
        return await withCheckedContinuation { (answer: CheckedContinuation<Data?, Never>) in
            var done = false
            func finish(_ png: Data?) {
                guard !done else { return }
                done = true
                answer.resume(returning: png)
            }
            web.callAsyncJavaScript(SVGIcons.draw, arguments: ["src": source, "side": SVGIcons.side, "dark": dark],
                                    in: nil, in: .defaultClient) { result in
                guard case .success(let value) = result, let text = value as? String, text.hasPrefix(prefix),
                      text.utf8.count < 2_000_000
                else { return finish(nil) }
                finish(Data(base64Encoded: String(text.dropFirst(prefix.count))))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + SVGIcons.patience) { [weak self] in
                guard !done else { return }
                finish(nil)
                self?.letGo()
            }
        }
    }

    /// The image is decoded and drawn in the web process; only the PNG it
    /// makes comes back. Kept to its proportions, centred in the square.
    /// An SVG takes its look from its <img> as it loads: detached, or not yet
    /// laid out, it is drawn light whatever the view's look, and kept so.
    /// A view made while Search was the other look takes on its own after
    /// a while on some Macs (#917): nothing is drawn before it has.
    private static let draw = """
    while (matchMedia('(prefers-color-scheme: dark)').matches !== dark) await new Promise(wait => setTimeout(wait, 20));
    const img = new Image();
    document.body.append(img);
    img.offsetWidth;
    img.src = src;
    await img.decode();
    const w = img.naturalWidth || side, h = img.naturalHeight || side;
    const scale = Math.min(side / w, side / h);
    const canvas = document.createElement('canvas');
    canvas.width = side; canvas.height = side;
    canvas.getContext('2d').drawImage(img, (side - w * scale) / 2, (side - h * scale) / 2, w * scale, h * scale);
    return canvas.toDataURL('image/png');
    """

    private func view() async -> WKWebView? {
        if let web, loaded { return web }
        if web == nil {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            config.applicationNameForUserAgent = Web.userAgentName
            config.mediaTypesRequiringUserActionForPlayback = .all
            let made = WKWebView(frame: NSRect(x: 0, y: 0, width: 16, height: 16), configuration: config)
            made.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            made.navigationDelegate = self
            web = made
            loaded = false
            // Nothing can be loaded into it but data: images.
            made.loadHTMLString(
                "<!doctype html><meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; img-src data:\">",
                baseURL: nil)
        }
        await withCheckedContinuation { waiting.append($0) }
        return loaded ? web : nil
    }

    private func ready(_ ok: Bool) {
        loaded = ok
        let all = waiting
        waiting.removeAll()
        all.forEach { $0.resume() }
    }

    private func letGoLater() {
        idle?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.running == 0 else { return }
            self.letGo()
        }
        idle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: work)
    }

    private func letGo() {
        idle?.cancel()
        idle = nil
        web?.navigationDelegate = nil
        web?.stopLoading()
        web = nil
        ready(false)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        // Only the empty page it starts on; never a site.
        decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === web else { return }
        ready(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === web else { return }
        letGo()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === web else { return }
        letGo()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === web else { return }
        letGo()
    }
}
