import Foundation

// Search a site from the address field, as in Arc (Settings › General):
// type the start of a site's name — "red", "yout", "chat" — and the list
// offers "Search Reddit"; Tab puts the site in the field as a small chip,
// and what is typed after it goes to that site's search. A short list of
// popular sites comes built in; a site you have been to that says where its
// search is (OpenSearch, as Chrome reads it) joins it by itself. Your own
// words ("yt cats", Settings › General › Site shortcuts) go on working
// as before, whether this is on or off.

struct SearchSite: Codable, Identifiable, Equatable {
    var id: String { host }
    let name: String
    /// The site, without its www.
    let host: String
    /// Where the words go: http or https, %s once (see Keyword.accepts).
    let template: String
    /// Other beginnings that name it: "yt" for YouTube, "so" for Stack Overflow.
    var aliases: [String] = []

    func url(for words: String) -> URL? { Engine.url(for: words, template: template) }
}

@MainActor
enum SiteSearch {
    /// Checked by hand on 28 Sep 2026, each opened with a word to find: the
    /// search comes back, or the site's sign-in or consent page does and
    /// goes on to it after (X, Claude, Google Maps).
    ///
    /// Made once: the field reads the list for every row on every key, and
    /// each making asked the system for the languages and region again.
    static var builtIn: [SearchSite] { made }
    private static let made: [SearchSite] = {
        [
            SearchSite(name: "Google", host: "google.com", template: "https://www.google.com/search?q=%s"),
            SearchSite(name: "Reddit", host: "reddit.com", template: "https://www.reddit.com/search/?q=%s"),
            SearchSite(name: "YouTube", host: "youtube.com", template: "https://www.youtube.com/results?search_query=%s", aliases: ["yt"]),
            SearchSite(name: "X", host: "x.com", template: "https://x.com/search?q=%s", aliases: ["twitter"]),
            SearchSite(name: "ChatGPT", host: "chatgpt.com", template: "https://chatgpt.com/?q=%s", aliases: ["gpt", "openai"]),
            SearchSite(name: "Claude", host: "claude.ai", template: "https://claude.ai/new?q=%s"),
            SearchSite(name: "Perplexity", host: "perplexity.ai", template: "https://www.perplexity.ai/search?q=%s"),
            SearchSite(name: "Wikipedia", host: "wikipedia.org",
                       template: "https://\(language).wikipedia.org/w/index.php?search=%s", aliases: ["wiki"]),
            SearchSite(name: "GitHub", host: "github.com", template: "https://github.com/search?q=%s", aliases: ["gh"]),
            SearchSite(name: "Stack Overflow", host: "stackoverflow.com", template: "https://stackoverflow.com/search?q=%s", aliases: ["so"]),
            SearchSite(name: "MDN", host: "developer.mozilla.org", template: "https://developer.mozilla.org/search?q=%s"),
            SearchSite(name: "Amazon", host: amazon, template: "https://www.\(amazon)/s?k=%s"),
            SearchSite(name: "Google Maps", host: "google.com/maps", template: "https://www.google.com/maps/search/%s", aliases: ["maps"]),
            SearchSite(name: "IMDb", host: "imdb.com", template: "https://www.imdb.com/find/?q=%s"),
            SearchSite(name: "Spotify", host: "open.spotify.com", template: "https://open.spotify.com/search/%s"),
            SearchSite(name: "Figma Community", host: "figma.com/community",
                       template: "https://www.figma.com/community/search?resource_type=mixed&sort_by=relevancy&query=%s"),
        ]
    }()

    /// Wikipedia in the Mac's first language.
    private static var language: String {
        let code = Locale.preferredLanguages.first.map { Locale(identifier: $0).language.languageCode?.identifier ?? "en" } ?? "en"
        return code.allSatisfy(\.isLetter) && code.count <= 3 ? code : "en"
    }

    /// Amazon's own shop for the Mac's region.
    private static var amazon: String {
        switch Locale.current.region?.identifier {
        case "FR": "amazon.fr"
        case "DE", "AT": "amazon.de"
        case "GB", "IE": "amazon.co.uk"
        case "IT": "amazon.it"
        case "ES": "amazon.es"
        case "NL": "amazon.nl"
        case "BE": "amazon.com.be"
        case "JP": "amazon.co.jp"
        case "CA": "amazon.ca"
        case "AU": "amazon.com.au"
        case "IN": "amazon.in"
        case "BR": "amazon.com.br"
        case "MX": "amazon.com.mx"
        default: "amazon.com"
        }
    }

    /// The site the words typed so far begin the name of, if any, two
    /// letters at least. A built-in one by the start of its name, its
    /// address or one of its other names; a site shortcut from Settings by
    /// its keyword; a learned one by the start of its address only — never
    /// by the name it gives itself, which could be anyone's ("Google", a
    /// bank's). Words with a space in them name only a site whose name has
    /// one: "google m" is Google Maps, "red panda" nothing.
    ///
    /// Which, when several begin that way: one the words name whole ("google",
    /// "yt"); else the one with the shortest name they begin — "goo" is Google,
    /// not Google Maps, which only "google m" or "maps" names — a built-in
    /// one before a learned one, and at a tie the one you go to most. A site
    /// you go to far more often still wins over a shorter name (`visits`:
    /// how often each has been visited, from the window's own history).
    /// `learnedToo`: the sites learned from visits are Personal's (see
    /// Profiles.swift); another profile's window is offered the built-in
    /// ones only, so no profile's field says where another has been.
    private struct BuiltInEntry {
        let site: SearchSite
        let spacedName: String?
        let compactNames: [String]
    }

    private struct LearnedEntry {
        let site: SearchSite
        let firstLabel: String
        let hostCount: Int
    }

    private static let builtInEntries: [BuiltInEntry] = builtIn.map { site in
        let lowerName = site.name.lowercased()
        let spaced = lowerName.contains(" ") ? lowerName : nil
        let host = site.host.hasPrefix("www.") ? String(site.host.dropFirst(4)) : site.host
        let compact = [lowerName.replacingOccurrences(of: " ", with: ""), host] + site.aliases
        return BuiltInEntry(site: site, spacedName: spaced, compactNames: compact)
    }

    private static let builtInRegistrable: Set<String> = Set(builtIn.map {
        Registrable.systemDomain(of: bare($0.host))
    })

    private static var shapeCache: [String: Shape?] = [:]

    private static func shape(for template: String) -> Shape? {
        if let cached = shapeCache[template] { return cached }
        let parsed = Shape(template)
        if shapeCache.count >= 512 { shapeCache.removeAll(keepingCapacity: true) }
        shapeCache[template] = parsed
        return parsed
    }

    private static func normalizedWord(_ typed: String) -> String {
        var clean = true
        var prevSpace = true
        var trailingSpace = false
        for b in typed.utf8 {
            if b >= 0x80 || (b >= 0x41 && b <= 0x5A) { clean = false; break }
            if b == 0x20 {
                if prevSpace { clean = false; break }
                prevSpace = true
                trailingSpace = true
            } else if b <= 0x20 {
                clean = false; break
            } else {
                prevSpace = false
                trailingSpace = false
            }
        }
        if clean && !trailingSpace { return typed }
        return typed.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func match(_ typed: String, learnedToo: Bool = true, keywords: [Keyword] = [],
                      visits: ([SearchSite]) -> [String: Int] = { _ in [:] }) -> SearchSite? {
        let word = normalizedWord(typed)
        guard word.count >= 2, !word.utf8.contains(0x2F) else { return nil }
        let spaced = word.utf8.contains(0x20)
        struct Found { let site: SearchSite; let length: Int; let whole: Bool; let builtIn: Bool }
        var found: [Found] = []
        if spaced {
            for entry in builtInEntries {
                guard let name = entry.spacedName, name.hasPrefix(word) else { continue }
                found.append(Found(site: entry.site, length: name.count, whole: name == word, builtIn: true))
            }
        } else {
            for entry in builtInEntries {
                var minLen = Int.max
                var isWhole = false
                for candidate in entry.compactNames where candidate.hasPrefix(word) {
                    let len = candidate.count
                    if len < minLen { minLen = len }
                    if candidate == word { isWhole = true }
                }
                guard minLen != Int.max else { continue }
                found.append(Found(site: entry.site, length: minLen, whole: isWhole, builtIn: true))
            }
        }
        for keyword in keywords where Keyword.accepts(keyword.template) {
            let key = keyword.keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let host = keyword.name
            let name = host.split(separator: ".").first.map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() } ?? key
            let site = SearchSite(
                name: name,
                host: host,
                template: keyword.template,
                aliases: [key]
            )
            let candidates: [String]
            if spaced {
                candidates = site.name.contains(" ") ? [site.name.lowercased()] : []
            } else {
                let bareHost = site.host.hasPrefix("www.") ? String(site.host.dropFirst(4)) : site.host
                candidates = [site.name.lowercased().replacingOccurrences(of: " ", with: ""), bareHost] + site.aliases
            }
            var minLen = Int.max
            var isWhole = false
            for candidate in candidates where candidate.hasPrefix(word) {
                let len = candidate.count
                if len < minLen { minLen = len }
                if candidate == word { isWhole = true }
            }
            guard minLen != Int.max else { continue }
            found.append(Found(site: site, length: minLen, whole: isWhole, builtIn: true))
        }
        if learnedToo, !spaced {
            for entry in learnedMatchEntries where entry.site.host.hasPrefix(word) {
                found.append(Found(site: entry.site, length: entry.hostCount,
                                   whole: word == entry.site.host || word == entry.firstLabel, builtIn: false))
            }
        }
        guard found.count > 1 else { return found.first?.site }
        let whole = found.filter(\.whole)
        let pool = whole.isEmpty ? found : whole
        guard pool.count > 1 else { return pool.first?.site }
        // History is read only when it has something to decide.
        let seen = visits(pool.map(\.site))
        func count(_ one: Found) -> Int { seen[one.site.host] ?? 0 }
        let ranked = pool.sorted { a, b in
            if a.builtIn != b.builtIn { return a.builtIn }
            if a.length != b.length { return a.length < b.length }
            return count(a) > count(b)
        }
        guard let first = ranked.first else { return nil }
        if whole.isEmpty, let busiest = ranked.max(by: { count($0) < count($1) }),
           count(busiest) >= 10, count(busiest) >= 3 * count(first) {
            return busiest.site
        }
        return first.site
    }

    static func words(in url: URL, searchedOn site: SearchSite) -> String? {
        guard let words = shape(for: site.template)?.words(in: url)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !words.isEmpty, words.count <= 200, !words.contains(where: \.isNewline) else { return nil }
        return words
    }

    static func pastSearches(on site: SearchSite, in traces: [History.Trace], most: Int = 50) -> [String] {
        guard let shape = shape(for: site.template) else { return [] }
        var seen: Set<String> = []
        var out: [String] = []
        for trace in traces {
            guard let words = shape.words(in: trace.url) else { continue }
            let clean = words.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.count <= 200, !clean.contains(where: \.isNewline),
                  seen.insert(clean.lowercased()).inserted else { continue }
            out.append(clean)
            if out.count == most { break }
        }
        return out
    }

    private struct Shape {
        let host: String
        let port: Int?
        let path: String
        let item: String?

        init?(_ template: String) {
            guard let parts = URLComponents(string: template.replacingOccurrences(of: "%s", with: "SEARCHWORDS")),
                  let host = parts.host?.lowercased() else { return nil }
            self.host = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            self.port = Self.nonstandardPort(in: parts)
            if let item = parts.queryItems?.first(where: { $0.value == "SEARCHWORDS" }) {
                path = parts.path
                self.item = item.name
            } else if parts.percentEncodedPath.hasSuffix("SEARCHWORDS") {
                path = String(parts.percentEncodedPath.dropLast("SEARCHWORDS".count))
                item = nil
            } else {
                return nil
            }
        }

        private static func matchesBareHost(_ rawHost: String, _ target: String) -> Bool {
            let h = rawHost.utf8
            let t = target.utf8
            var start = h.startIndex
            var count = h.count
            if count >= 4 {
                let i0 = start
                let i1 = h.index(after: i0)
                let i2 = h.index(after: i1)
                let i3 = h.index(after: i2)
                if (h[i0] | 0x20) == 0x77 && (h[i1] | 0x20) == 0x77 && (h[i2] | 0x20) == 0x77 && h[i3] == 0x2E {
                    start = h.index(after: i3)
                    count -= 4
                }
            }
            if count == t.count {
                var hi = start
                var ti = t.startIndex
                var asciiOnly = true
                while hi < h.endIndex {
                    let hb = h[hi]
                    if hb >= 0x80 { asciiOnly = false; break }
                    let lhb = (hb >= 0x41 && hb <= 0x5A) ? (hb | 0x20) : hb
                    if lhb != t[ti] { return false }
                    hi = h.index(after: hi)
                    ti = t.index(after: ti)
                }
                if asciiOnly { return true }
            }
            var lowered = rawHost.lowercased()
            if lowered.hasPrefix("www.") { lowered = String(lowered.dropFirst(4)) }
            return lowered == target
        }

        func words(in url: URL) -> String? {
            guard let rawHost = url.host(percentEncoded: false), Self.matchesBareHost(rawHost, self.host) else { return nil }
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  Self.nonstandardPort(in: parts) == port else { return nil }
            if let item {
                guard parts.path == path || parts.path == path + "/" || path == parts.path + "/" else { return nil }
                return parts.percentEncodedQueryItems?.first(where: { $0.name == item })?.value?
                    .replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            }
            guard parts.percentEncodedPath.hasPrefix(path) else { return nil }
            let rest = String(parts.percentEncodedPath.dropFirst(path.count))
            guard !rest.isEmpty, !rest.contains("/") else { return nil }
            return rest.removingPercentEncoding
        }

        private static func nonstandardPort(in parts: URLComponents) -> Int? {
            let scheme = parts.scheme?.lowercased()
            guard let port = parts.port, !(scheme == "http" && port == 80), !(scheme == "https" && port == 443) else { return nil }
            return port
        }
    }

    private static var file: URL { Store.file("search-sites.json") }
    private static var loaded: [SearchSite]?
    private static var cachedLearnedEntries: [LearnedEntry]?
    static let most = 40

    private static func makeLearnedEntries(_ sites: [SearchSite]) -> [LearnedEntry] {
        sites.map { site in
            let label = site.host.split(separator: ".").first.map(String.init) ?? site.host
            return LearnedEntry(site: site, firstLabel: label, hostCount: site.host.count)
        }
    }

    private static var learnedMatchEntries: [LearnedEntry] {
        if let cachedLearnedEntries { return cachedLearnedEntries }
        let entries = makeLearnedEntries(learned)
        cachedLearnedEntries = entries
        return entries
    }

    static var learned: [SearchSite] {
        if let loaded { return loaded }
        let read = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([SearchSite].self, from: $0) } ?? []
        let kept = read.filter { Keyword.accepts($0.template) && sameSite($0.template, $0.host) }
            .map { SearchSite(name: $0.host, host: $0.host, template: $0.template) }
        loaded = kept
        cachedLearnedEntries = makeLearnedEntries(kept)
        return kept
    }

    static let lookup = """
    (function () {
      var link = document.querySelector('link[rel~="search"][type="application/opensearchdescription+xml"][href]');
      return link ? link.href : null;
    })();
    """

    private static var attempted: Set<String> = []
    private static let attemptedLimit = 512

    private static var session: URLSession {
        ProxyNetwork.kept("site-search", for: Profile.personalID) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.httpCookieStorage = nil
            configuration.httpShouldSetCookies = false
            configuration.httpCookieAcceptPolicy = .never
            configuration.urlCredentialStorage = nil
            configuration.urlCache = nil
            configuration.timeoutIntervalForRequest = 10
            configuration.timeoutIntervalForResource = 15
            configuration.httpMaximumConnectionsPerHost = 2
            ProxyNetwork.stamp(configuration, for: Profile.personalID)
            return URLSession(configuration: configuration)
        }
    }

    static func learn(from page: URL, description: URL) {
        guard page.scheme == "https", description.scheme == "https",
              let host = siteHost(page.absoluteString), sameSite(description.absoluteString, host),
              !builtInRegistrable.contains(Registrable.systemDomain(of: host)),
              !learned.contains(where: { $0.host == host }) else { return }
        if attempted.count >= attemptedLimit { attempted.removeAll(keepingCapacity: true) }
        guard attempted.insert(host).inserted else { return }
        var request = URLRequest(url: description, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpShouldHandleCookies = false
        let task = session.dataTask(with: request)
        let delegate = OpenSearchTaskDelegate(host: host, limit: 64 * 1024)
        delegate.start(task: task)
    }

    static func adopt(host: String, template: String) {
        guard Keyword.accepts(template), sameSite(template, host),
              !learned.contains(where: { $0.host == host }) else { return }
        var list = learned + [SearchSite(name: host, host: host, template: template)]
        if list.count > most { list.removeFirst(list.count - most) }
        loaded = list
        cachedLearnedEntries = makeLearnedEntries(list)
        let snapshot = list
        Disk.write(file) { try? JSONEncoder().encode(snapshot) }
    }

    static func forget() {
        loaded = []
        cachedLearnedEntries = []
        attempted.removeAll()
        try? FileManager.default.removeItem(at: file)
    }

    private nonisolated static func bare(_ host: String) -> String {
        let first = host.split(separator: "/").first.map(String.init) ?? host
        return first.hasPrefix("www.") ? String(first.dropFirst(4)) : first
    }

    private nonisolated static func siteHost(_ address: String) -> String? {
        guard let url = URL(string: address.replacingOccurrences(of: "%s", with: "x")),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    nonisolated static func sameSite(_ address: String, _ host: String) -> Bool {
        guard let other = siteHost(address) else { return false }
        let mine = bare(host)
        return other == mine || Registrable.systemDomain(of: other) == Registrable.systemDomain(of: mine)
    }
}

/// An OpenSearch description: its short name, and the address its HTML
/// results come from, with the words as %s. Anything it asks for besides
/// the words — a page number, a language — is left out if optional, and the
/// description refused if not.
enum OpenSearch {
    static func parse(_ data: Data) -> (name: String, template: String)? {
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), var template = reader.template else { return nil }
        template = template.replacingOccurrences(of: "{searchTerms}", with: "%s")
        template = template.replacing(#/\{[^{}]*\?\}/#, with: "")
        guard !template.contains("{"), template.components(separatedBy: "%s").count == 2 else { return nil }
        return (reader.name, template)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var name = ""
        var template: String?
        private var inName = false

        func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let local = element.split(separator: ":").last.map(String.init) ?? element
            if local == "ShortName" { inName = true }
            if local == "Url", template == nil,
               (attributes["type"] ?? "").lowercased() == "text/html",
               (attributes["method"] ?? "get").lowercased() == "get",
               let found = attributes["template"] {
                template = found
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inName { name += string }
        }

        func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
            let local = element.split(separator: ":").last.map(String.init) ?? element
            if local == "ShortName" { inName = false }
        }
    }
}

private final class OpenSearchTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let host: String
    private let limit: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var aborted = false
    private var retainSelf: OpenSearchTaskDelegate?

    init(host: String, limit: Int) {
        self.host = host
        self.limit = limit
    }

    func start(task: URLSessionDataTask) {
        lock.lock()
        retainSelf = self
        lock.unlock()
        task.delegate = self
        task.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        let next = request.url
        let allowed = next?.scheme == "https" && next.map { SiteSearch.sameSite($0.absoluteString, host) } == true
        completionHandler(allowed ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.expectedContentLength <= Int64(limit) else {
            lock.lock()
            aborted = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if response.expectedContentLength > 0 {
            lock.lock()
            buffer.reserveCapacity(Int(response.expectedContentLength))
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if aborted {
            lock.unlock()
            dataTask.cancel()
            return
        }
        if buffer.count + data.count > limit {
            aborted = true
            buffer = Data()
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let ok = error == nil && !aborted && !buffer.isEmpty
        let data = ok ? buffer : Data()
        buffer = Data()
        retainSelf = nil
        lock.unlock()
        guard ok, let found = OpenSearch.parse(data) else { return }
        let host = self.host
        let template = found.template
        Task { @MainActor in
            SiteSearch.adopt(host: host, template: template)
        }
    }
}
