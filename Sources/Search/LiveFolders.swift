import AppKit

// Live folders, as Arc's: a pin folder filled from a web feed — a blog's
// RSS, a GitHub repository's releases.atom or commits.atom — rather than by
// hand. It holds the feed's latest posts, each a line that opens its page in
// a new tab as a bookmark would; never a pin, never carried in or out.
//
// Only where pin folders are (Settings › Spaces & Pins › Folders in pinned
// rows, with Pinned rows): with the switch off nothing is fetched.
//
// Fetched when made, a little after launch, every half hour while Search
// runs, and on Refresh in the folder's menu. Each fetch is a plain request
// on a session of its own that keeps nothing: no cookies sent or taken, no
// sign-in of any space, no cache, and it gives up past a timeout or 2 MB.
// One that fails keeps the posts the folder had; its heading says so in its
// tooltip and nothing else.
//
// The feed's address and its posts are kept with the folder in
// pin-folders.json (PinFolder.feed, .items).

@MainActor
enum LiveFolders {
    /// Arc keeps a live folder short; a column 260 points wide wants it so.
    nonisolated static let most = 12
    static let every: TimeInterval = 30 * 60
    /// Folders whose last fetch failed: their tooltip says so.
    private(set) static var failed: Set<UUID> = []
    /// Folders being fetched now: a second Refresh waits for the first.
    private static var fetching: Set<UUID> = []
    private static var validators: [URL: Feed.Validator] = [:]
    private static var inFlight: [URL: Task<Feed.RefreshResult, Never>] = [:]
    private static let maxConcurrentRefreshes = 4
    private static var timer: Timer?

    /// At launch: a first fetch once the windows are up, then every half
    /// hour.
    static func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: every, repeats: true) { _ in
            MainActor.assumeIsolated { refreshAll() }
        }
        timer?.tolerance = 5 * 60 // Lets macOS batch this wakeup with others.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { refreshAll() }
    }

    /// Every live folder of every space, while the switch is on.
    static func refreshAll() {
        guard Shared.prefs.showsPinFolders else { return }
        PinFolders.load()
        var targets: [(space: UUID, id: UUID)] = []
        for (space, folders) in PinFolders.bySpace {
            for folder in folders where folder.isLive {
                targets.append((space, folder.id))
            }
        }
        guard !targets.isEmpty else { return }
        Task {
            await withTaskGroup(of: Void.self) { group in
                var nextIndex = 0
                let initial = min(maxConcurrentRefreshes, targets.count)
                for _ in 0..<initial {
                    let target = targets[nextIndex]
                    nextIndex += 1
                    group.addTask { @MainActor in
                        await refreshNow(target.id, in: target.space)
                    }
                }
                while await group.next() != nil {
                    guard nextIndex < targets.count else { continue }
                    let target = targets[nextIndex]
                    nextIndex += 1
                    group.addTask { @MainActor in
                        await refreshNow(target.id, in: target.space)
                    }
                }
            }
        }
    }

    static func isFetching(_ id: UUID) -> Bool { fetching.contains(id) }

    static func refresh(_ id: UUID, in space: UUID) {
        Task { await refreshNow(id, in: space) }
    }

    private static func coalescedRefresh(_ url: URL) async -> Feed.RefreshResult {
        if let existing = inFlight[url] {
            return await existing.value
        }
        let validator = validators[url]
        let task = Task { await Feed.refresh(url, validator: validator) }
        inFlight[url] = task
        let result = await task.value
        inFlight[url] = nil
        if case .updated(_, let updatedValidator) = result, let updatedValidator {
            validators[url] = updatedValidator
        }
        return result
    }

    static func refreshNow(_ id: UUID, in space: UUID) async {
        guard let feed = PinFolders.folders(space).first(where: { $0.id == id })?.feed,
              fetching.insert(id).inserted else { return }
        let result = await coalescedRefresh(feed)
        fetching.remove(id)
        var folders = PinFolders.folders(space)
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .notModified:
            if failed.remove(id) != nil {
                PinFolders.set(space, folders, from: nil, always: true)
            }
        case .updated(let read, _):
            let wasFailed = failed.remove(id) != nil
            folders[index].items = Feed.keepingIDs(read.items, from: folders[index].items ?? [])
            PinFolders.set(space, folders, from: nil, always: wasFailed)
        case .failure:
            let newlyFailed = failed.insert(id).inserted
            PinFolders.set(space, folders, from: nil, always: newlyFailed)
        }
    }

    /// New Live Folder: the address asked for, a feed found there, and a
    /// folder made with its name and posts. Nothing is made for an address
    /// with no feed; it says so.
    static func ask(for browser: Browser, in parent: UUID?) {
        Ask.name("New Live Folder",
                 detail: "A feed’s address, or a site’s that has one. Its latest posts fill the folder, kept fresh every half hour.",
                 placeholder: "https://example.com/feed.xml", confirm: "Add") { text in
            guard let url = Feed.address(text) else {
                Ask.tell("That isn’t a web address", detail: "A feed’s address starts with https:// or http://.")
                return
            }
            Task {
                switch await Feed.load(url) {
                case .success(let read):
                    browser.newLiveFolder(read, in: parent)
                case .failure(let problem):
                    Ask.tell("No feed found", detail: problem.said(url))
                }
            }
        }
    }

    /// A folder deleted: nothing more to say about it.
    static func forget(_ id: UUID) {
        failed.remove(id)
        var activeFeeds = Set<URL>()
        for folders in PinFolders.bySpace.values {
            for folder in folders where folder.id != id {
                if let feed = folder.feed { activeFeeds.insert(feed) }
            }
        }
        validators = validators.filter { activeFeeds.contains($0.key) }
    }

    static func clearValidators() {
        validators.removeAll()
    }
}

extension Browser {
    /// A live folder made from a feed read, inside `parent` if one may be
    /// made there, else at the top. None from a private window, which keeps
    /// no folders (#1930).
    @discardableResult
    func newLiveFolder(_ read: Feed.Read, in parent: UUID? = nil) -> UUID? {
        guard !privateWindow else { return nil }
        var folders = pinFolders
        let parent = PinTree.canMake(in: parent, in: folders) ? parent : nil
        let made = PinFolder(id: UUID(), name: String(read.title.prefix(200)), parent: parent,
                             feed: read.feed, items: read.items)
        folders.append(made)
        objectWillChange.send()
        PinFolders.set(spaceID, folders, from: self)
        return made.id
    }

    /// A post picked: its page in a new tab in front, as a bookmark opened
    /// in a new tab. The folder's line stays a line, not a pin. It came
    /// from no page, so it goes among the tabs as ⌘T's does (`loose`):
    /// with a grouped tab in front it went into that group (idea 978).
    func openFeedItem(_ item: FeedItem) {
        open(item.link, foreground: true, from: active, loose: true)
    }
}

/// A feed fetched and read. Pure but for `load`, so the tests can hold it.
enum Feed {
    /// What a feed said: its name, its address (the one found, when a page's
    /// was given), and its latest posts, at most LiveFolders.most.
    struct Read: Equatable, Sendable {
        var title: String
        var feed: URL
        var items: [FeedItem]
    }

    struct Validator: Equatable, Sendable {
        var etag: String?
        var lastModified: String?
    }

    enum RefreshResult: Equatable, Sendable {
        case updated(Read, Validator?)
        case notModified
        case failure(Problem)
    }

    private enum FetchOutcome: Sendable {
        case data(Data, Validator?)
        case notModified
        case failure(Problem)
    }

    enum Problem: Error, Equatable, Sendable {
        case network, tooBig, notAFeed

        func said(_ url: URL) -> String {
            switch self {
            case .network: "\(url.host() ?? url.absoluteString) couldn’t be reached."
            case .tooBig: "What \(url.host() ?? url.absoluteString) sent is too large to be a feed."
            case .notAFeed: "There’s no RSS or Atom feed at \(url.absoluteString), nor one that page points to."
            }
        }
    }

    static let maxBytes = 2_000_000

    /// What was typed, as an address: a bare `example.com/feed` is https.
    static func address(_ text: String) -> URL? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        let full = text.contains("://") ? text : "https://" + text
        guard let url = URL(string: full), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// A session of its own that keeps nothing and sends no sign-in.
    static var session: URLSession {
        ProxyNetwork.kept("live-folders") {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.httpCookieAcceptPolicy = .never
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            config.httpMaximumConnectionsPerHost = 4
            config.httpAdditionalHeaders = [
                "Accept": "application/rss+xml, application/atom+xml, application/xml;q=0.9, text/xml;q=0.9, text/html;q=0.5, */*;q=0.1",
            ]
            ProxyNetwork.stamp(config)
            return URLSession(configuration: config)
        }
    }

    private final class ConditionalCache: @unchecked Sendable {
        struct Entry {
            var validator: Validator
            var read: Read
        }

        private let lock = NSLock()
        private let limit = 64
        private var entries: [URL: Entry] = [:]
        private var order: [URL] = []

        func get(_ url: URL) -> Entry? {
            lock.lock()
            defer { lock.unlock() }
            return entries[url]
        }

        func set(_ url: URL, validator: Validator, read: Read) {
            lock.lock()
            defer { lock.unlock() }
            if entries[url] == nil {
                order.append(url)
                if order.count > limit {
                    let dropped = order.removeFirst()
                    entries.removeValue(forKey: dropped)
                }
            }
            entries[url] = Entry(validator: validator, read: read)
        }

        func remove(_ url: URL) {
            lock.lock()
            defer { lock.unlock() }
            if entries.removeValue(forKey: url) != nil {
                order.removeAll { $0 == url }
            }
        }

        func clear() {
            lock.lock()
            defer { lock.unlock() }
            entries.removeAll()
            order.removeAll()
        }
    }

    private static let loadCache = ConditionalCache()

    static func clearLoadCache() {
        loadCache.clear()
    }

    /// The feed at `url`, or, for a page, the feed the page points to.
    static func load(_ url: URL) async -> Result<Read, Problem> {
        let cached = loadCache.get(url)
        switch await refresh(url, validator: cached?.validator) {
        case .updated(let read, let validator):
            if let validator {
                loadCache.set(url, validator: validator, read: read)
            } else {
                loadCache.remove(url)
            }
            return .success(read)
        case .notModified:
            if let cached { return .success(cached.read) }
            return .failure(.network)
        case .failure(let problem):
            return .failure(problem)
        }
    }

    static func refresh(_ url: URL, validator: Validator?, session: URLSession? = nil) async -> RefreshResult {
        let activeSession = session ?? Self.session
        switch await fetch(url, validator: validator, session: activeSession) {
        case .failure(let problem): return .failure(problem)
        case .notModified: return .notModified
        case .data(let data, let nextValidator):
            if let read = parse(data, url: url) { return .updated(read, nextValidator) }
            guard let found = discover(data, page: url), found != url else { return .failure(.notAFeed) }
            switch await fetch(found, validator: nil, session: activeSession) {
            case .failure(let problem): return .failure(problem)
            case .notModified: return .notModified
            case .data(let data, let discoveredValidator):
                return parse(data, url: found).map { .updated($0, discoveredValidator) } ?? .failure(.notAFeed)
            }
        }
    }

    private final class FeedFetch: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let limit: Int
        private let validator: Validator?
        private var received = Data()
        private var responseValidator: Validator?
        private var notModified = false
        private var failure: Problem?
        private var cancelled = false
        private var done: CheckedContinuation<FetchOutcome, Never>?
        private var task: URLSessionDataTask?

        init(limit: Int, validator: Validator?) {
            self.limit = limit
            self.validator = validator
        }

        func run(url: URL, over session: URLSession) async -> FetchOutcome {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if cancelled {
                        lock.unlock()
                        continuation.resume(returning: .failure(.network))
                        return
                    }
                    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                    request.httpShouldHandleCookies = false
                    if let etag = validator?.etag, !etag.isEmpty {
                        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
                    }
                    if let lastModified = validator?.lastModified, !lastModified.isEmpty {
                        request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
                    }
                    let dataTask = session.dataTask(with: request)
                    dataTask.delegate = self
                    self.done = continuation
                    self.task = dataTask
                    lock.unlock()
                    dataTask.resume()
                }
            } onCancel: {
                lock.lock()
                cancelled = true
                let current = task
                lock.unlock()
                current?.cancel()
            }
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse {
                if http.statusCode == 304 {
                    lock.lock()
                    notModified = true
                    lock.unlock()
                    completionHandler(.cancel)
                    return
                }
                if !(200..<300).contains(http.statusCode) {
                    lock.lock()
                    failure = .network
                    lock.unlock()
                    completionHandler(.cancel)
                    return
                }
                let etag = http.value(forHTTPHeaderField: "ETag")
                let lastModified = http.value(forHTTPHeaderField: "Last-Modified")
                if etag != nil || lastModified != nil {
                    lock.lock()
                    responseValidator = Validator(etag: etag, lastModified: lastModified)
                    lock.unlock()
                }
            }
            if response.expectedContentLength > Int64(limit) {
                lock.lock()
                failure = .tooBig
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > 0 {
                lock.lock()
                received.reserveCapacity(Int(response.expectedContentLength))
                lock.unlock()
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if failure != nil || notModified {
                lock.unlock()
                return
            }
            if received.count + data.count > limit {
                failure = .tooBig
                received = Data()
                lock.unlock()
                dataTask.cancel()
                return
            }
            received.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let continuation = done
            done = nil
            self.task = nil
            let outcome: FetchOutcome
            if notModified {
                outcome = .notModified
            } else if let failure {
                outcome = .failure(failure)
            } else if error != nil {
                outcome = .failure(.network)
            } else {
                outcome = .data(received, responseValidator)
            }
            lock.unlock()
            continuation?.resume(returning: outcome)
        }
    }

    private static func fetch(_ url: URL, validator: Validator?, session: URLSession) async -> FetchOutcome {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return .failure(.notAFeed) }
        return await FeedFetch(limit: maxBytes, validator: validator).run(url: url, over: session)
    }

    /// A refetch's posts wearing the ids they already had, by link, so the
    /// column doesn't draw the same post anew and an unchanged feed changes
    /// nothing on disk.
    static func keepingIDs(_ fresh: [FeedItem], from old: [FeedItem]) -> [FeedItem] {
        let ids = Dictionary(old.map { ($0.link, $0.id) }, uniquingKeysWith: { a, _ in a })
        return fresh.map { item in
            var item = item
            if let id = ids[item.link] { item.id = id }
            return item
        }
    }

    // MARK: - reading

    /// RSS 2.0 (and 1.0) or Atom; nil for anything else, a web page among
    /// them. A feed that breaks off part way keeps the posts read before.
    static func parse(_ data: Data, url: URL) -> Read? {
        let reader = FeedReader(base: url)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        parser.parse()
        guard reader.isFeed else { return nil }
        var seen = Set<URL>()
        let items = reader.items.filter { seen.insert($0.link).inserted }.prefix(LiveFolders.most)
        let title = clean(reader.title ?? "", html: false)
        return Read(title: title.isEmpty ? (url.host() ?? "Live Folder") : title, feed: url, items: Array(items))
    }

    /// A page's own feed: the first `<link rel="alternate">` of an RSS or
    /// Atom type in it, against the page's address.
    static func discover(_ data: Data, page: URL) -> URL? {
        guard let html = String(data: data.prefix(maxBytes), encoding: .utf8)
                ?? String(data: data.prefix(maxBytes), encoding: .isoLatin1) else { return nil }
        let pattern = #/<link\b[^>]*>/#.ignoresCase()
        var cursor = html.startIndex
        while cursor < html.endIndex, let tag = html[cursor...].firstMatch(of: pattern) {
            cursor = tag.range.upperBound
            let attributes = Self.attributes(String(tag.output))
            let rel = (attributes["rel"] ?? "").lowercased().split(separator: " ")
            let type = (attributes["type"] ?? "").lowercased()
            guard rel.contains("alternate"), type == "application/rss+xml" || type == "application/atom+xml",
                  let href = attributes["href"].map({ decode($0) }),
                  let url = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: page)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http"
            else { continue }
            return url
        }
        return nil
    }

    /// A tag's attributes, names lowercased, quoted either way or not.
    private static func attributes(_ tag: String) -> [String: String] {
        var out: [String: String] = [:]
        for match in tag.matches(of: #/([A-Za-z_:][-A-Za-z0-9_:.]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/#) {
            let value = match.output.2 ?? match.output.3 ?? match.output.4 ?? ""
            out[String(match.output.1).lowercased()] = String(value)
        }
        return out
    }

    /// A title as a line: tags taken out of one sent as HTML, entities a
    /// feed escaped twice read, and the spaces made one.
    static func clean(_ text: String, html: Bool) -> String {
        var text = text
        if html { text = text.replacing(#/<[^>]*>/#, with: "") }
        text = decode(text)
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The entities a title carries most: &amp; and friends, and numbers.
    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let named = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
                     "#39": "'", "hellip": "…", "mdash": "—", "ndash": "–", "rsquo": "’", "lsquo": "‘",
                     "rdquo": "”", "ldquo": "“"]
        return text.replacing(#/&(#[xX][0-9A-Fa-f]{1,6}|#[0-9]{1,7}|[A-Za-z]{2,8});/#) { match in
            let name = String(match.output.1)
            if let known = named[name] ?? named[name.lowercased()] { return known }
            let number: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") { number = UInt32(name.dropFirst(2), radix: 16) }
            else if name.hasPrefix("#") { number = UInt32(name.dropFirst()) }
            else { number = nil }
            return number.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? String(match.output.0)
        }
    }
}

/// XMLParser's delegate for RSS and Atom: the feed's title, and each post's
/// title and link. Text is taken from the title, link and guid directly in a
/// channel, feed, item or entry, so a post's source or media title is not.
private final class FeedReader: NSObject, XMLParserDelegate {
    let base: URL
    var isFeed = false
    var title: String?
    var items: [FeedItem] = []

    private var path: [String] = []
    private var inPost = false
    private var postTitle: String?
    private var postHTML = false
    private var postLink: String?
    private var postGuid: String?
    private var guidIsLink = true
    /// The element whose text is being gathered, and how deep it started.
    private var gathering: (name: String, depth: Int)?
    private var text = ""
    private var titleHTML = false

    init(base: URL) { self.base = base }

    private static func local(_ name: String) -> String {
        name.split(separator: ":").last.map(String.init)?.lowercased() ?? name.lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String] = [:]) {
        let name = Self.local(elementName)
        let parent = path.last
        path.append(name)
        if path.count == 1 { isFeed = ["rss", "feed", "rdf"].contains(name) }
        guard isFeed, gathering == nil else { return }
        switch name {
        case "item", "entry":
            inPost = true
            postTitle = nil; postLink = nil; postGuid = nil; postHTML = false; guidIsLink = true
        case "title" where parent == "item" || parent == "entry" || parent == "channel" || parent == "feed":
            gathering = (name, path.count)
            text = ""
            titleHTML = ["html", "xhtml"].contains(attributes["type"]?.lowercased() ?? "")
        case "link" where inPost && (parent == "item" || parent == "entry"):
            if let href = attributes["href"] {
                // Atom: the page is the alternate link, or one with no rel.
                let rel = attributes["rel"]?.lowercased() ?? "alternate"
                if rel == "alternate", postLink == nil { postLink = href }
            } else {
                gathering = (name, path.count)
                text = ""
            }
        case "guid" where inPost && parent == "item":
            guidIsLink = attributes["isPermaLink"]?.lowercased() != "false"
            gathering = (name, path.count)
            text = ""
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if gathering != nil { text += string }
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if gathering != nil, let string = String(data: CDATABlock, encoding: .utf8) { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        let name = Self.local(elementName)
        defer { path.removeLast() }
        if let gathering, gathering.depth == path.count, gathering.name == name {
            self.gathering = nil
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "title":
                if inPost { postTitle = value; postHTML = titleHTML } else if title == nil { title = value }
            case "link": if postLink == nil, !value.isEmpty { postLink = value }
            case "guid": postGuid = value
            default: break
            }
            return
        }
        guard (name == "item" || name == "entry"), inPost else { return }
        inPost = false
        let raw = postLink ?? (guidIsLink ? postGuid : nil)
        guard let raw, let link = URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines), relativeTo: base)?.absoluteURL,
              let scheme = link.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { return }
        var said = Feed.clean(postTitle ?? "", html: postHTML)
        // No title: where it goes, as a bookmark with none reads.
        if said.isEmpty { said = (link.host() ?? "") + (link.path() == "/" ? "" : link.path()) }
        items.append(FeedItem(id: UUID(), title: String(said.prefix(300)), link: link))
        // Enough, with room for repeats: the rest of a long feed goes unread.
        if items.count >= LiveFolders.most * 2 { parser.abortParsing() }
    }
}
