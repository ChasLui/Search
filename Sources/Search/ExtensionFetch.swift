import Foundation
import WebKit

// An extension's own fetch to a site it has been granted, sent as Chrome
// sends it: with the site's SameSite=Lax cookies.
//
// WebKit counts every request an extension's page or worker makes to
// another site as cross-site, so a site's SameSite=Lax cookies never go
// with it. Claude in Chrome's panel asks claude.ai/api/bootstrap with
// credentials, gets no session, and says "Log in" although its tabs are
// signed in (#837). Chrome counts a host the extension has been granted as
// same-site.
//
// So the shim sends such a fetch — credentials "include" or "same-origin"
// (the default) from the extension's own page or worker to another http(s)
// origin, and any fetch from its worker to an app on this Mac (localhost:
// WebKit holds a worker to CORS there, and Eagle's app sends no CORS
// headers) — here, over a native port. WebKit
// says which extension opened the port; no page or other extension can
// speak for it. Here, and only for an address that
// extension has been granted (checked again on every redirect: a hop to an
// address it isn't granted fails the fetch), it goes out with the cookies a
// top-level request would carry — Lax and Strict alike, as Chrome sends
// them for a granted host — from the store the tabs of the extension's
// window use, never a private tab's, and comes back in chunks as it
// arrives, so a stream of server-sent events stays a stream. What the site
// sets comes back into that store, held to the rules a browser holds a
// response to (accepts). Anything else is answered "pass", and WebKit's own
// fetch runs.
//
// A site that frames itself in the panel (ChatGPT's) is not helped: its
// frame's requests are WebKit's, and WebKit's own fix for them isn't in a
// shipping macOS yet.
//
// `extensions.credentialedFetch` (default on, not in Settings) turns it
// off, from the next request.

@available(macOS 15.4, *)
@MainActor
enum ExtensionFetch {
    static let name = ExtensionShims.application + ".fetch"
    static let key = "extensions.credentialedFetch"
    static var on: Bool { Store.settings.object(forKey: key) as? Bool ?? true }

    static var trace: [[String: Any]] = []
    static func note(_ entry: @autoclosure () -> [String: Any], enabled: Bool = Store.testing) {
        guard enabled else { return }
        trace.append(entry())
        if trace.count > 200 { trace.removeFirst(trace.count - 200) }
    }

    private static var open: [ObjectIdentifier: PortSession] = [:]

    static func connect(_ port: WKWebExtension.MessagePort, from context: WKWebExtensionContext) {
        let session = PortSession(port: port, context: context)
        let key = ObjectIdentifier(session)
        open[key] = session
        session.onEnd = { open[key] = nil }
    }

    /// The extension's own grant for this address, as Chrome's same-site
    /// rule reads it: explicit, or by its manifest.
    static func granted(_ url: URL, to context: WKWebExtensionContext, allowDeclaredLoopback: Bool = true) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else { return false }
        let status = context.permissionStatus(for: url)
        if status == .grantedExplicitly || status == .grantedImplicitly { return true }
        return allowDeclaredLoopback && loopback(url) && declares(url, in: context.webExtension.manifest)
    }

    private nonisolated static let loopbackPatternRegex = try! NSRegularExpression(pattern: #"^(\*|https?)://(localhost|127\.0\.0\.1|\[::1\]):(\d{1,5}|\*)/"#)
    private nonisolated static let setCookieSplitRegex = try! NSRegularExpression(pattern: #",(?=\s*[^;,=\s]+=)"#)
    private nonisolated static let disallowedRegexFeatures = try! NSRegularExpression(pattern: #"\\[1-9]|\\k<|\(\?<?[=!]"#)
    private nonisolated static let tokenTable: [Bool] = {
        var table = [Bool](repeating: false, count: 256)
        for byte in "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz".utf8 {
            table[Int(byte)] = true
        }
        return table
    }()

    private nonisolated static func isToken(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        for byte in text.utf8 where !tokenTable[Int(byte)] { return false }
        return true
    }

    private nonisolated static let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "search.extension-fetch.delegate"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private final class SessionRouter: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let xhr: Bool

        init(xhr: Bool) {
            self.xhr = xhr
        }

        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let refuse = xhr && challenge.protectionSpace.authenticationMethod != NSURLAuthenticationMethodServerTrust
            completionHandler(refuse ? .cancelAuthenticationChallenge : .performDefaultHandling, nil)
        }

        private var active: [ObjectIdentifier: FetchTask] = [:]

        nonisolated func register(_ fetchTask: FetchTask, for task: URLSessionTask) {
            lock.lock()
            active[ObjectIdentifier(task)] = fetchTask
            lock.unlock()
        }

        nonisolated func unregister(_ task: URLSessionTask) {
            lock.lock()
            active.removeValue(forKey: ObjectIdentifier(task))
            lock.unlock()
        }

        nonisolated private func fetchTask(for task: URLSessionTask) -> FetchTask? {
            lock.lock()
            defer { lock.unlock() }
            return active[ObjectIdentifier(task)]
        }

        nonisolated private func takeFetchTask(for task: URLSessionTask) -> FetchTask? {
            lock.lock()
            defer { lock.unlock() }
            return active.removeValue(forKey: ObjectIdentifier(task))
        }

        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let fetchTask = fetchTask(for: task) else {
                completionHandler(nil)
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    fetchTask.handleRedirect(response: response, newRequest: request, completionHandler: completionHandler)
                }
            }
        }

        nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let fetchTask = fetchTask(for: dataTask) else {
                completionHandler(.cancel)
                return
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    fetchTask.handleResponse(response, completionHandler: completionHandler)
                }
            }
        }

        nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty, let fetchTask = fetchTask(for: dataTask) else { return }
            fetchTask.streamBuffer.append(data, task: dataTask)
        }

        nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let fetchTask = takeFetchTask(for: task) else { return }
            fetchTask.streamBuffer.complete(error: error)
        }
    }

    private nonisolated static let router = SessionRouter(xhr: false)
    private nonisolated static let xhrRouter = SessionRouter(xhr: true)

    private static func sharedSession(for profile: UUID, xhr: Bool) -> URLSession {
        ProxyNetwork.kept(xhr ? "extension-xhr" : "extension-fetch", for: profile) {
            let configuration = URLSessionConfiguration.ephemeral
            if xhr { configuration.urlCredentialStorage = nil }
            configuration.httpShouldSetCookies = false
            configuration.httpCookieAcceptPolicy = .never
            configuration.httpCookieStorage = nil
            configuration.urlCache = nil
            configuration.httpMaximumConnectionsPerHost = 16
            configuration.timeoutIntervalForRequest = 24 * 3600
            ProxyNetwork.stamp(configuration, for: profile)
            return URLSession(configuration: configuration, delegate: xhr ? xhrRouter : router, delegateQueue: delegateQueue)
        }
    }

    /// An app on this Mac its manifest names with a port, as Chrome takes
    /// it: "http://localhost:41595/*" (好采助手's, for Eagle). WebKit can't
    /// parse a pattern with a port and drops it, so the extension was
    /// granted nothing there. Only loopback, only the scheme, host and port
    /// named, and only what it asks for outright (host_permissions, or an
    /// MV2 extension's permissions), never an optional one.
    nonisolated static func declares(_ url: URL, in manifest: [String: Any]) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return false }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let named = ((manifest["host_permissions"] as? [Any] ?? []) + (manifest["permissions"] as? [Any] ?? [])).compactMap { $0 as? String }
        let cleanHost = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        for pattern in named {
            let fullRange = NSRange(pattern.startIndex..., in: pattern)
            guard let match = loopbackPatternRegex.firstMatch(in: pattern, range: fullRange),
                  let found = Range(match.range, in: pattern) else { continue }
            let parts = pattern[found].dropLast().components(separatedBy: "://")
            guard parts.count == 2, let colon = parts[1].lastIndex(of: ":") else { continue }
            let (s, rawH, p) = (parts[0].lowercased(), String(parts[1][..<colon]).lowercased(), String(parts[1][parts[1].index(after: colon)...]))
            guard s == "*" ? (scheme == "http" || scheme == "https") : s == scheme else { continue }
            let h = rawH.hasPrefix("[") && rawH.hasSuffix("]") ? String(rawH.dropFirst().dropLast()) : rawH
            guard h == cleanHost else { continue }
            if p == "*" || Int(p) == port { return true }
        }
        return false
    }

    /// An app on this Mac: localhost, 127.0.0.1 or [::1].
    nonisolated static func loopback(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", let host = url.host else { return false }
        return loopbackHost(host)
    }

    /// localhost and every name under it; 127.0.0.0/8 and 0.0.0.0, however
    /// written (127.1, 2130706433…); ::1, :: and ::ffff:127.0.0.0/104. A
    /// trailing dot or brackets change nothing.
    nonisolated static func loopbackHost(_ raw: String) -> Bool {
        var host = raw.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        if host == "localhost" || host.hasSuffix(".localhost") { return true }
        var v4 = in_addr()
        if !host.contains(":"), inet_aton(host, &v4) == 1 {
            let address = UInt32(bigEndian: v4.s_addr)
            return address >> 24 == 127 || address == 0
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, host, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        let zeros = bytes[0..<15].allSatisfy { $0 == 0 }
        if zeros && (bytes[15] == 0 || bytes[15] == 1) { return true }        // :: and ::1
        let mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
        return mapped && bytes[12] == 127                                       // ::ffff:127.0.0.0/104
    }

    // MARK: - which store

    /// The store whose cookies go: that of the windows the request can
    /// belong to — the ones whose side panel shows the extension, else every
    /// window — only when they all share one. A shared controller serves several
    /// profiles, and a worker doesn't say which window it is for: with
    /// windows of different profiles or spaces open, it isn't known whose
    /// sign-in to send, and nothing is ("pass"). The extension's popup does:
    /// the window it was opened from, as Chrome sends the popup's profile's
    /// cookies — with a second window on another space, Monarch's "Connect
    /// Amazon" found Amazon signed out and did nothing (idea 1045). Never a
    /// private tab's store: panelStore never returns one.
    static func store(for context: WKWebExtensionContext, popup: Bool = false) -> WKWebsiteDataStore? {
        guard let owner = Extensions.owner(of: context) else { return nil }
        if popup, ExtensionPopup.shared.owner === owner, let browser = ExtensionPopup.shared.browser(for: context.uniqueIdentifier) {
            return browser.panelStore(browser.spaceID)
        }
        let showing = owner.browsers.filter { browser in
            if browser.sidePanelShown, case .page(let id, _, _)? = browser.sidePanel { return id == context.uniqueIdentifier }
            return false
        }
        let candidates = showing.isEmpty ? owner.browsers : showing
        return only(candidates.map { $0.panelStore($0.spaceID) })
    }

    /// The one store, if they are all that one.
    nonisolated static func only<T: AnyObject>(_ stores: [T]) -> T? {
        guard let first = stores.first, stores.allSatisfy({ $0 === first }) else { return nil }
        return first
    }

    // MARK: - which cookies go

    /// Whether a top-level request to `url` would carry `cookie`, SameSite
    /// aside. Never a partitioned one: its partition is another site's top
    /// level, never this request's.
    nonisolated static func sends(_ cookie: HTTPCookie, to url: URL, at now: Date) -> Bool {
        guard let request = CookieRequest(url) else { return false }
        return sends(cookie, to: request, at: now)
    }

    struct CookieRequest {
        let host: String
        let path: String
        let https: Bool

        init?(_ url: URL) {
            guard let host = url.host?.lowercased(), !host.isEmpty else { return nil }
            self.host = host
            path = ExtensionFetch.rawPath(url)
            https = url.scheme?.lowercased() == "https"
        }
    }

    nonisolated static func sends(_ cookie: HTTPCookie, to request: CookieRequest, at now: Date) -> Bool {
        guard domainMatches(request.host, cookie.domain) else { return false }
        if cookie.isSecure && !request.https { return false }
        if let expires = cookie.expiresDate, expires <= now { return false }
        guard pathMatches(request.path, cookie.path) else { return false }
        return !partitioned(cookie)
    }

    /// The request's path as sent, percent-encoded, its trailing slash kept.
    nonisolated static func rawPath(_ url: URL) -> String {
        let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        return path.isEmpty ? "/" : path
    }

    /// RFC 6265 domain-match: a host-only cookie (no leading dot) is its host
    /// alone; a domain cookie its domain and every name under it.
    nonisolated static func domainMatches(_ host: String, _ cookieDomain: String) -> Bool {
        // Too long to match, told without lowercasing it. Plain ASCII only:
        // another letter can grow shorter in lowercase.
        if cookieDomain.utf8.count > host.utf8.count + 1, cookieDomain.utf8.allSatisfy({ $0 < 0x80 }) { return false }
        let domain = cookieDomain.lowercased()
        guard domain.hasPrefix(".") else { return host == domain }
        let bare = domain.dropFirst()
        return !bare.isEmpty && (host == bare || host.hasSuffix(domain))
    }

    /// RFC 6265 path-match.
    nonisolated static func pathMatches(_ path: String, _ cookiePath: String) -> Bool {
        let prefix = cookiePath.isEmpty ? "/" : cookiePath
        return path == prefix || (path.hasPrefix(prefix) && (prefix.hasSuffix("/") || path.dropFirst(prefix.count).first == "/"))
    }

    /// A cookie kept for one top-level site (CHIPS, or WebKit's own
    /// partitioning): Foundation names its partition StoragePartition.
    nonisolated static func partitioned(_ cookie: HTTPCookie) -> Bool {
        for (key, value) in cookie.properties ?? [:] where key.rawValue.lowercased().contains("partition") {
            if let text = value as? String, text.isEmpty { continue }
            return true
        }
        return false
    }

    // MARK: - which cookies are kept

    /// One Set-Cookie line, read: the cookie, and whether it named a Domain
    /// (Foundation keeps that only as a leading dot it may also add itself).
    struct SetCookie {
        let cookie: HTTPCookie
        let namedDomain: Bool
    }

    /// The cookies a response sets, one Set-Cookie at a time; a
    /// `Partitioned` one is left out — Foundation would keep it unpartitioned.
    nonisolated static func setCookies(_ header: String, for url: URL) -> [SetCookie] {
        var pieces: [String] = []
        if header.contains(",") {
            let range = NSRange(header.startIndex..., in: header)
            var start = header.startIndex
            for match in setCookieSplitRegex.matches(in: header, range: range) {
                guard let comma = Range(match.range, in: header) else { continue }
                pieces.append(String(header[start..<comma.lowerBound]))
                start = comma.upperBound
            }
            pieces.append(String(header[start...]))
        } else {
            pieces.append(header)
        }
        return pieces.flatMap { piece -> [SetCookie] in
            let attributes = piece.split(separator: ";").dropFirst().map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if attributes.contains(where: { $0 == "partitioned" || $0.hasPrefix("partitioned=") }) { return [] }
            let named = attributes.contains { $0.hasPrefix("domain=") && $0.count > "domain=".count }
            return HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": piece], for: url).map { SetCookie(cookie: $0, namedDomain: named) }
        }
    }

    /// Whether a browser would take this cookie from a response from `url`
    /// (RFC 6265bis): Foundation's parser checks none of it, and would let
    /// evil.example set a cookie for google.com, or for all of .com.
    /// `stored`: the cookies of that name already kept, for the rule that a
    /// response not over https never replaces nor removes a Secure one.
    /// `isSuffix`: the public suffix test (nil: none known, so a named
    /// Domain is taken only when it is the host itself).
    nonisolated static func accepts(_ set: SetCookie, from url: URL, stored: [HTTPCookie],
                                    isSuffix: ((String) -> Bool)?) -> Bool {
        let cookie = set.cookie
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        let secureResponse = url.scheme?.lowercased() == "https"
        let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let address = host.contains(":") || host.allSatisfy { $0.isNumber || $0 == "." }
        // Its domain is the host, or one the host is under.
        guard domain == host || host.hasSuffix("." + domain) else { return false }
        if set.namedDomain {
            // An address takes host-only cookies only.
            if address { return false }
            if domain != host {
                // Never a public suffix (com, co.uk, github.io), and never
                // without a list to tell.
                guard domain.contains("."), let isSuffix, !isSuffix(domain) else { return false }
            }
        }
        // Secure only from https.
        if cookie.isSecure && !secureResponse { return false }
        // Prefixes.
        if cookie.name.lowercased().hasPrefix("__secure-") && !(cookie.isSecure && secureResponse) { return false }
        if cookie.name.lowercased().hasPrefix("__host-") && !(cookie.isSecure && secureResponse && !set.namedDomain && cookie.path == "/") { return false }
        // Leave Secure cookies alone: not replaced, nor removed, by a
        // response that isn't https.
        if !secureResponse {
            for old in stored where old.isSecure && old.name == cookie.name {
                let oldDomain = old.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                let overlap = oldDomain == domain || oldDomain.hasSuffix("." + domain) || domain.hasSuffix("." + oldDomain)
                if overlap && (pathMatches(cookie.path, old.path) || pathMatches(old.path, cookie.path)) { return false }
            }
        }
        return true
    }

    private struct CookieSnapshot: @unchecked Sendable {
        let hostOnly: [String: [HTTPCookie]]
        let domainSuffix: [String: [HTTPCookie]]
        let byName: [String: [HTTPCookie]]
        let builtAt: ContinuousClock.Instant

        nonisolated static func build(_ cookies: [HTTPCookie]) -> CookieSnapshot {
            var hostOnly: [String: [HTTPCookie]] = [:]
            var domainSuffix: [String: [HTTPCookie]] = [:]
            var byName: [String: [HTTPCookie]] = [:]
            for cookie in cookies where !ExtensionFetch.partitioned(cookie) {
                byName[cookie.name, default: []].append(cookie)
                let domain = cookie.domain.lowercased()
                if domain.hasPrefix(".") {
                    let bare = String(domain.dropFirst())
                    if !bare.isEmpty {
                        domainSuffix[bare, default: []].append(cookie)
                    }
                } else {
                    hostOnly[domain, default: []].append(cookie)
                }
            }
            return CookieSnapshot(hostOnly: hostOnly, domainSuffix: domainSuffix, byName: byName, builtAt: .now)
        }

        nonisolated func matching(host: String, path: String, isHTTPS: Bool, now: Date) -> [HTTPCookie] {
            var matched: [HTTPCookie] = []
            func collect(_ candidates: [HTTPCookie]) {
                for cookie in candidates {
                    if let expires = cookie.expiresDate, expires <= now { continue }
                    if cookie.isSecure && !isHTTPS { continue }
                    guard ExtensionFetch.pathMatches(path, cookie.path) else { continue }
                    matched.append(cookie)
                }
            }
            if let exact = hostOnly[host] {
                collect(exact)
            }
            var suffix = Substring(host)
            while !suffix.isEmpty {
                if let list = domainSuffix[String(suffix)] {
                    collect(list)
                }
                guard let dot = suffix.firstIndex(of: ".") else { break }
                suffix = suffix[suffix.index(after: dot)...]
            }
            return matched
        }
    }

    private struct CookieBox: @unchecked Sendable {
        let cookies: [HTTPCookie]
    }

    @MainActor
    private final class CookieStoreCache: NSObject, WKHTTPCookieStoreObserver {
        private static let ttl: Duration = .seconds(5)
        weak var store: WKWebsiteDataStore?
        private var generation: UInt64 = 0
        private var cached: CookieSnapshot?
        private var inFlight: (generation: UInt64, task: Task<CookieSnapshot, Never>)?
        var fetchCount = 0
        var hitCount = 0

        init(store: WKWebsiteDataStore) {
            self.store = store
            super.init()
            store.httpCookieStore.add(self)
        }

        nonisolated func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.invalidate() }
            } else {
                Task { @MainActor [weak self] in self?.invalidate() }
            }
        }

        func invalidate() {
            generation &+= 1
            cached = nil
            inFlight = nil
        }

        func snapshot(for store: WKWebsiteDataStore) async -> CookieSnapshot {
            if let cached, ContinuousClock.now - cached.builtAt < Self.ttl {
                hitCount += 1
                return cached
            }
            if let flight = inFlight, flight.generation == generation {
                hitCount += 1
                return await flight.task.value
            }
            let startGen = generation
            fetchCount += 1
            let jar = store.httpCookieStore
            let task = Task<CookieSnapshot, Never> { @MainActor in
                let all = await jar.allCookies()
                if all.count >= 256 {
                    let box = CookieBox(cookies: all)
                    return await Task.detached(priority: .userInitiated) {
                        CookieSnapshot.build(box.cookies)
                    }.value
                }
                return CookieSnapshot.build(all)
            }
            inFlight = (startGen, task)
            let built = await task.value
            if generation == startGen {
                cached = built
                if inFlight?.generation == startGen {
                    inFlight = nil
                }
            }
            return built
        }
    }

    private static var cookieCaches: [ObjectIdentifier: CookieStoreCache] = [:]

    private static func cookieCache(for store: WKWebsiteDataStore) -> CookieStoreCache {
        if cookieCaches.count > 16 {
            cookieCaches = cookieCaches.filter { $0.value.store != nil }
        }
        let id = ObjectIdentifier(store)
        if let existing = cookieCaches[id], existing.store === store {
            return existing
        }
        let created = CookieStoreCache(store: store)
        cookieCaches[id] = created
        return created
    }

    static func invalidateCookieCache(for store: WKWebsiteDataStore) {
        cookieCaches[ObjectIdentifier(store)]?.invalidate()
    }

    static func cookieCacheStats(for store: WKWebsiteDataStore) -> (fetches: Int, hits: Int) {
        guard let cache = cookieCaches[ObjectIdentifier(store)], cache.store === store else { return (0, 0) }
        return (cache.fetchCount, cache.hitCount)
    }

    static func cookies(for url: URL, in store: WKWebsiteDataStore) async -> [HTTPCookie] {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return [] }
        let isHTTPS = url.scheme?.lowercased() == "https"
        let path = rawPath(url)
        let now = Date()
        let snapshot = await cookieCache(for: store).snapshot(for: store)
        return snapshot.matching(host: host, path: path, isHTTPS: isHTTPS, now: now)
    }

    static func keep(_ response: HTTPURLResponse, in store: WKWebsiteDataStore, for context: WKWebExtensionContext?) async {
        guard let url = response.url, let context, granted(url, to: context),
              let header = response.value(forHTTPHeaderField: "Set-Cookie") else { return }
        let sets = setCookies(header, for: url)
        guard !sets.isEmpty else { return }
        let now = Date()
        let secureResponse = url.scheme?.lowercased() == "https"
        let needsExisting = !secureResponse || sets.contains { ($0.cookie.expiresDate ?? .distantFuture) <= now }
        let cache = cookieCache(for: store)
        let byName: [String: [HTTPCookie]] = needsExisting ? (await cache.snapshot(for: store)).byName : [:]
        let isSuffix = Passkeys.publicSuffix.map { test in { (name: String) in test(name as CFString) } }

        enum CookieOp {
            case delete(HTTPCookie)
            case set(HTTPCookie)
        }
        var ops: [(key: String, op: CookieOp)] = []
        var seenKeys: Set<String> = []
        var hasDuplicateKey = false
        for set in sets {
            let cookie = set.cookie
            let named = byName[cookie.name] ?? []
            guard accepts(set, from: url, stored: named, isSuffix: isSuffix) else {
                note(["refused": cookie.name, "from": url.host ?? ""])
                continue
            }
            let targetDomain = cookie.domain.lowercased()
            let opKey = "\(cookie.name)\u{0}\(targetDomain)\u{0}\(cookie.path)"
            if !seenKeys.insert(opKey).inserted { hasDuplicateKey = true }
            if let expires = cookie.expiresDate, expires <= now {
                for old in named where old.domain.lowercased() == targetDomain && old.path == cookie.path {
                    ops.append((opKey, .delete(old)))
                }
            } else {
                ops.append((opKey, .set(cookie)))
            }
        }
        guard !ops.isEmpty else { return }
        let jar = store.httpCookieStore
        if ops.count == 1 {
            switch ops[0].op {
            case .delete(let old): await jar.deleteCookie(old)
            case .set(let cookie): await jar.setCookie(cookie)
            }
        } else if hasDuplicateKey {
            for entry in ops {
                switch entry.op {
                case .delete(let old): await jar.deleteCookie(old)
                case .set(let cookie): await jar.setCookie(cookie)
                }
            }
        } else {
            await withTaskGroup(of: Void.self) { group in
                for entry in ops {
                    switch entry.op {
                    case .delete(let old):
                        let box = CookieBox(cookies: [old])
                        group.addTask { @MainActor in await jar.deleteCookie(box.cookies[0]) }
                    case .set(let cookie):
                        let box = CookieBox(cookies: [cookie])
                        group.addTask { @MainActor in await jar.setCookie(box.cookies[0]) }
                    }
                }
            }
        }
        cache.invalidate()
    }

    // MARK: - its own header rules

    // An extension's declarativeNetRequest rules that change request
    // headers apply, in Chrome, to its own requests too. WebKit applies them
    // to the requests it sends, but a fetch sent here goes without: VOT's
    // translation request lost the headers its rule sets for its service
    // (Sec-Vtrans-*, its User-Agent, no Origin) and was refused. So the
    // shim hands the extension's own rules over with each fetch, and the
    // ones that match it are applied here: only for an extension that may
    // use declarativeNetRequest, only to an address it has (every request
    // here is one; a redirect is checked again), and never to the headers
    // below, which are the browser's to set.

    /// Never changed by a rule: how the request is framed and sent, and its
    /// cookies (which come from the store, see `sign`).
    nonisolated static let neverByRule: Set<String> = [
        "host", "content-length", "transfer-encoding", "connection", "keep-alive", "te", "trailer", "upgrade", "expect",
        "cookie", "cookie2", "accept-encoding",
    ]

    nonisolated static func ruleMayChange(_ name: String) -> Bool {
        guard isToken(name) else { return false }
        let lower = name.lowercased()
        return !neverByRule.contains(lower) && !lower.hasPrefix("proxy-")
    }

    /// A header value that would end its line: CR, LF or NUL, looked for
    /// one scalar at a time — "\r\n" is a single Character to Swift, and
    /// a check for "\r" or "\n" passed it.
    nonisolated static func breaksLine(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0 == "\r" || $0 == "\n" || $0 == "\0" }
    }

    struct HeaderChange: Equatable {
        let name: String
        let operation: String
        let value: String?
    }

    /// What the rules that match this request do to its headers, as Chrome
    /// orders them: the highest priority first; an allow rule at the same
    /// or a higher priority than a header rule cancels it; for each header
    /// the first rule decides — a set or a remove ends it, an append lets
    /// only later appends add to it. Nothing for a request to an app on this
    /// Mac may touch its Origin or Sec-* headers: local apps go by Origin.
    /// Matching stops at `deadline` (nothing is changed then); nil if so.
    nonisolated static func headerChanges(_ rules: [[String: Any]], url: URL, method: String,
                                          deadline: Date = .distantFuture) -> [HeaderChange]? {
        let checkDeadline = deadline != .distantFuture
        guard !rules.isEmpty else {
            return checkDeadline && Date() >= deadline ? nil : []
        }
        guard let host = url.host?.lowercased() else {
            return checkDeadline && Date() >= deadline ? nil : []
        }
        let lowerMethod = method.lowercased()
        let address = url.absoluteString
        var matching: [(priority: Int, id: Int, type: String, rule: [String: Any])] = []
        for (index, rule) in rules.enumerated() {
            if checkDeadline && (index & 15) == 0 && Date() >= deadline { return nil }
            guard let action = rule["action"] as? [String: Any],
                  let type = action["type"] as? String,
                  type == "modifyHeaders" || type == "allow",
                  let verdict = ruleMatchesPreparsed(
                      rule["condition"] as? [String: Any] ?? [:],
                      host: host,
                      address: address,
                      lowerMethod: lowerMethod,
                      deadline: deadline
                  )
            else { continue }
            guard verdict else { continue }
            matching.append(((rule["priority"] as? Int) ?? 1, (rule["id"] as? Int) ?? 0, type, rule))
        }
        if checkDeadline && Date() >= deadline { return nil }
        guard !matching.isEmpty else { return [] }
        let allowedAbove = matching.filter { $0.type == "allow" }.map(\.priority).max()
        let ordered = matching.filter { item in item.type == "modifyHeaders" && (allowedAbove.map { item.priority > $0 } ?? true) }
            .sorted { $0.priority != $1.priority ? $0.priority > $1.priority : $0.id < $1.id }
        let local = loopback(url)
        var first = [String: String](), changes: [HeaderChange] = []
        for item in ordered {
            for entry in ((item.rule["action"] as? [String: Any])?["requestHeaders"] as? [[String: Any]]) ?? [] {
                guard let name = entry["header"] as? String, ruleMayChange(name),
                      let operation = entry["operation"] as? String, ["set", "remove", "append"].contains(operation) else { continue }
                let key = name.lowercased()
                if local && (key == "origin" || key.hasPrefix("sec-")) { continue }
                let value = entry["value"] as? String
                if operation != "remove" {
                    guard let value, !breaksLine(value) else { continue }
                }
                if let decided = first[key], decided != "append" || operation != "append" { continue }
                if first[key] == nil { first[key] = operation }
                changes.append(HeaderChange(name: name, operation: operation, value: value))
            }
        }
        return changes
    }

    nonisolated static func apply(_ changes: [HeaderChange], to request: inout URLRequest) {
        for change in changes {
            switch change.operation {
            case "remove": request.setValue(nil, forHTTPHeaderField: change.name)
            case "set": request.setValue(change.value, forHTTPHeaderField: change.name)
            default: if let value = change.value { request.addValue(value, forHTTPHeaderField: change.name) }
            }
        }
    }

    /// Whether a rule's condition takes this request, as Chrome reads it
    /// for a request the extension itself makes: resource type
    /// xmlhttprequest, from no tab and no site. A condition this can't
    /// judge (domainType, initiator domains), or a regexFilter Chrome
    /// wouldn't take, doesn't match. Nil if the deadline passed.
    nonisolated static func ruleMatches(_ c: [String: Any], url: URL, method: String, deadline: Date = .distantFuture) -> Bool? {
        guard let host = url.host?.lowercased() else { return false }
        return ruleMatchesPreparsed(c, host: host, address: url.absoluteString, lowerMethod: method.lowercased(), deadline: deadline)
    }

    private nonisolated static func anyStringMatches(_ raw: Any?, equals target: String) -> Bool? {
        guard let list = raw as? [Any] else { return nil }
        for item in list {
            if let s = item as? String, s.caseInsensitiveCompare(target) == .orderedSame {
                return true
            }
        }
        return false
    }

    private nonisolated static func anyDomainMatches(_ raw: Any?, host: String) -> Bool? {
        guard let list = raw as? [Any] else { return nil }
        let hostCount = host.utf8.count
        for item in list {
            guard let rawDomain = item as? String else { continue }
            let d = rawDomain.lowercased()
            let dCount = d.utf8.count
            if hostCount == dCount {
                if host == d { return true }
            } else if hostCount > dCount {
                if host.hasSuffix(d) {
                    let dotIdx = host.utf8.index(host.utf8.endIndex, offsetBy: -(dCount + 1))
                    if host.utf8[dotIdx] == 0x2E { return true }
                }
            }
        }
        return false
    }

    private nonisolated static func anyIntMatches(_ raw: Any?, equals target: Int) -> Bool? {
        guard let list = raw as? [Any] else { return nil }
        for item in list {
            if let v = item as? Int, v == target { return true }
        }
        return false
    }

    private nonisolated static func ruleMatchesPreparsed(
        _ c: [String: Any],
        host: String,
        address: String,
        lowerMethod: String,
        deadline: Date
    ) -> Bool? {
        if c["domainType"] != nil || c["initiatorDomains"] != nil || c["domains"] != nil { return false }
        if let matched = anyDomainMatches(c["requestDomains"], host: host), !matched { return false }
        if let matched = anyDomainMatches(c["excludedRequestDomains"], host: host), matched { return false }
        if let matched = anyStringMatches(c["resourceTypes"], equals: "xmlhttprequest"), !matched { return false }
        if let matched = anyStringMatches(c["excludedResourceTypes"], equals: "xmlhttprequest"), matched { return false }
        if let matched = anyStringMatches(c["requestMethods"], equals: lowerMethod), !matched { return false }
        if let matched = anyStringMatches(c["excludedRequestMethods"], equals: lowerMethod), matched { return false }
        if let matched = anyIntMatches(c["tabIds"], equals: -1), !matched { return false }
        if let matched = anyIntMatches(c["excludedTabIds"], equals: -1), matched { return false }
        let sensitive = c["isUrlFilterCaseSensitive"] as? Bool ?? false
        if let filter = c["urlFilter"] as? String {
            guard filter.utf8.count <= 4096, address.utf8.count <= 8192, !tooSlow("url:" + filter) else { return false }
            let started = Date()
            let found = urlFilterMatches(filter, address, caseSensitive: sensitive, deadline: deadline)
            if Date().timeIntervalSince(started) > 0.02 { markTooSlow("url:" + filter) }
            guard let found else { return nil }
            guard found else { return false }
        }
        if let source = c["regexFilter"] as? String {
            guard address.utf16.count <= 2048, !tooSlow(source), let regex = compiled(source, caseSensitive: sensitive) else { return false }
            let started = Date()
            let found = regexMatches(regex, address, deadline: deadline)
            if Date().timeIntervalSince(started) > 0.02 { markTooSlow(source) }
            return found
        }
        return true
    }

    /// A regexFilter as Chrome takes it (RE2): not over 2 KB, and nothing
    /// RE2 has no word for — backreferences, lookaround. ICU, which runs it
    /// here, backtracks where RE2 doesn't, so also nothing that makes a
    /// match take without end: a quantifier on a group that has a
    /// quantifier or an alternation inside, or more than one unbounded
    /// quantifier (two from the start, `^…`): each more multiplies the work
    /// by the address's length.
    nonisolated static func regexAllowed(_ source: String) -> Bool {
        guard !source.isEmpty, source.utf8.count <= 2048 else { return false }
        if disallowedRegexFeatures.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) != nil { return false }
        var groups: [Bool] = []   // per open group: something inside multiplies
        var escaped = false, inClass = false, lastClosedRisky = false, unbounded = 0, quantifiers = 0
        let chars = Array(source)
        var index = 0
        while index < chars.count {
            let ch = chars[index]
            defer { index += 1 }
            if escaped { escaped = false; lastClosedRisky = false; continue }
            if ch == "\\" { escaped = true; continue }
            if inClass { if ch == "]" { inClass = false }; lastClosedRisky = false; continue }
            switch ch {
            case "[": inClass = true; lastClosedRisky = false
            case "(": groups.append(false); lastClosedRisky = false
            case "|": if !groups.isEmpty { groups[groups.count - 1] = true }; lastClosedRisky = false
            case ")":
                let risky = groups.popLast() ?? false
                if risky, !groups.isEmpty { groups[groups.count - 1] = true }
                lastClosedRisky = risky
            case "*", "+", "?", "{":
                if lastClosedRisky { return false }
                quantifiers += 1
                if !groups.isEmpty { groups[groups.count - 1] = true }
                lastClosedRisky = false
                if ch == "{" {
                    var body = ""
                    while index + 1 < chars.count && chars[index + 1] != "}" { index += 1; body.append(chars[index]) }
                    index += 1
                    let bounds = body.split(separator: ",", omittingEmptySubsequences: false)
                    if bounds.count == 2, bounds[1].isEmpty || (Int(bounds[1]) ?? 1000) > 10 { unbounded += 1 }
                } else if ch != "?" { unbounded += 1 }
                // A lazy or possessive mark after a quantifier is part of it.
                if index + 1 < chars.count, chars[index + 1] == "?" || chars[index + 1] == "+" { index += 1 }
            default: lastClosedRisky = false
            }
        }
        // ICU tries a match at every place in the address: unanchored, each
        // unbounded quantifier more multiplies the work by its length.
        // And not too many optional or bounded ones: a?ⁿaⁿ takes 2ⁿ steps.
        return unbounded <= (source.hasPrefix("^") ? 2 : 1) && quantifiers <= 16
    }

    /// Patterns (regexes, and urlFilters as "url:…") that once took over
    /// 20 ms on an address: never tried again
    /// this run (their rules don't match). ICU reports progress (and so can
    /// be stopped) between attempts at each place in the address, not inside
    /// one attempt: one that backtracks runs on (measured: `^(a|aa)*c$` over
    /// 60 characters ran 0.6 s past a 50 ms deadline). So a request waits
    /// for matching no longer than its budget
    /// (see `within`), and a slow pattern isn't given a second go.
    nonisolated(unsafe) private static var slow = Set<String>()
    nonisolated private static let slowLock = NSLock()
    nonisolated static func tooSlow(_ source: String) -> Bool { slowLock.lock(); defer { slowLock.unlock() }; return slow.contains(source) }
    nonisolated static func markTooSlow(_ source: String) { slowLock.lock(); slow.insert(source); slowLock.unlock() }

    /// Compiled once, kept for the next request.
    nonisolated(unsafe) private static let regexCache: NSCache<NSString, NSRegularExpression> = {
        let cache = NSCache<NSString, NSRegularExpression>()
        cache.countLimit = 1000
        return cache
    }()
    nonisolated(unsafe) private static let rejectedRegexCache: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 1000
        return cache
    }()

    nonisolated static func compiled(_ source: String, caseSensitive: Bool) -> NSRegularExpression? {
        let key = ((caseSensitive ? "1" : "0") + source) as NSString
        if let regex = regexCache.object(forKey: key) { return regex }
        if rejectedRegexCache.object(forKey: key) != nil { return nil }
        guard regexAllowed(source),
              let regex = try? NSRegularExpression(pattern: source, options: caseSensitive ? [] : [.caseInsensitive]) else {
            rejectedRegexCache.setObject(NSNumber(value: true), forKey: key)
            return nil
        }
        regexCache.setObject(regex, forKey: key)
        return regex
    }

    /// A match, given up at the deadline (nil then).
    nonisolated static func regexMatches(_ regex: NSRegularExpression, _ address: String, deadline: Date) -> Bool? {
        var found = false, late = false
        let text = address as NSString
        regex.enumerateMatches(in: address, options: [.reportProgress], range: NSRange(location: 0, length: text.length)) { result, _, stop in
            if result != nil { found = true; stop.pointee = true }
            else if Date() >= deadline { late = true; stop.pointee = true }
        }
        return late && !found ? nil : found
    }

    /// Chrome's urlFilter, matched without a regular expression: `||`
    /// anchors at the start of a domain label, `|` at the start or end of
    /// the address, `*` is anything, `^` a separator (or the end). At worst
    /// address × pattern steps; never backtracks without end.
    nonisolated static func urlFilterMatches(_ filter: String, _ address: String, caseSensitive: Bool,
                                             deadline: Date = .distantFuture) -> Bool? {
        var pattern = Array((caseSensitive ? filter : filter.lowercased()).unicodeScalars)
        let text = Array((caseSensitive ? address : address.lowercased()).unicodeScalars)
        var domainAnchor = false, startAnchor = false, endAnchor = false
        if pattern.count >= 2, pattern[0] == "|", pattern[1] == "|" { domainAnchor = true; pattern.removeFirst(2) }
        else if pattern.first == "|" { startAnchor = true; pattern.removeFirst() }
        if pattern.last == "|" { endAnchor = true; pattern.removeLast() }
        var starts: [Int]
        if domainAnchor {
            var colon: Int?
            let limit = max(text.count - 2, 0)
            var idx = 0
            while idx < limit {
                if text[idx] == ":", text[idx + 1] == "/", text[idx + 2] == "/" { colon = idx; break }
                idx += 1
            }
            guard let colon else { return false }
            let hostStart = colon + 3
            var hostEnd = hostStart
            while hostEnd < text.count {
                let sc = text[hostEnd]
                if sc == "/" || sc == "?" || sc == "#" { break }
                hostEnd += 1
            }
            starts = [hostStart]
            for k in hostStart..<hostEnd where text[k] == "." { starts.append(k + 1) }
        } else if startAnchor {
            starts = [0]
        } else {
            starts = [-1]
        }
        let separator = { (c: Unicode.Scalar) -> Bool in
            !(c.properties.isAlphabetic || (c >= "0" && c <= "9") || c == "_" || c == "-" || c == "." || c == "%")
        }
        for start in starts {
            guard let matched = wildcard(pattern, text, textStart: start < 0 ? 0 : start, leadingStar: start < 0,
                                         toEnd: endAnchor, separator: separator, deadline: deadline) else { return nil }
            if matched { return true }
        }
        return false
    }

    nonisolated private static func wildcard(_ p: [Unicode.Scalar], _ t: [Unicode.Scalar], textStart: Int, leadingStar: Bool,
                                             toEnd: Bool, separator: (Unicode.Scalar) -> Bool, deadline: Date) -> Bool? {
        var i = 0, j = textStart, star = leadingStar ? -1 : Int.min, mark = textStart, steps = 0
        while j < t.count {
            steps += 1
            if steps & 0xFFF == 0, Date() >= deadline { return nil }
            if i < p.count, p[i] == "*" { star = i; mark = j; i += 1; continue }
            if i < p.count, p[i] == "^" ? separator(t[j]) : p[i] == t[j] { i += 1; j += 1; continue }
            if !toEnd, i == p.count { return true }
            if star >= -1 { i = star + 1; mark += 1; j = mark; continue }
            return false
        }
        while i < p.count, p[i] == "*" || p[i] == "^" { i += 1 }
        return i == p.count
    }

    /// Whichever comes first, once.
    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
    }

    /// `work` off the main actor; nil if it hasn't finished within `seconds`
    /// (it is then left to finish on its own, unwaited for).
    /// Each extension's matching, on a queue of its own: work given up on
    /// keeps one thread at most, never one per request. Past a few waiting,
    /// a new one isn't queued at all (nil, as if late).
    private final class Lane: @unchecked Sendable {
        let queue: DispatchQueue
        private let lock = NSLock()
        private var waiting = 0
        init(_ id: String) { queue = DispatchQueue(label: "search.extension-fetch.rules." + id, qos: .userInitiated) }
        func enter() -> Bool { lock.lock(); defer { lock.unlock() }; guard waiting < 4 else { return false }; waiting += 1; return true }
        func leave() { lock.lock(); waiting -= 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return waiting }
    }
    nonisolated(unsafe) private static var lanes: [String: Lane] = [:]
    nonisolated private static let lanesLock = NSLock()
    nonisolated private static func lane(_ id: String) -> Lane {
        lanesLock.lock(); defer { lanesLock.unlock() }
        if let lane = lanes[id] { return lane }
        let lane = Lane(id)
        lanes[id] = lane
        return lane
    }
    /// Test runs: how many of an extension's matchings are queued or running.
    nonisolated static func waiting(for id: String) -> Int { lane(id).count }

    private final class WorkItemBox: @unchecked Sendable {
        let item: DispatchWorkItem
        init(_ item: DispatchWorkItem) { self.item = item }
    }

    nonisolated static func within<T: Sendable>(_ seconds: TimeInterval, lane id: String,
                                                _ work: @escaping @Sendable () -> T) async -> T? {
        let lane = lane(id)
        guard lane.enter() else { return nil }
        return await withCheckedContinuation { (finished: CheckedContinuation<T?, Never>) in
            let once = Once()
            let timeoutBox = WorkItemBox(DispatchWorkItem {
                if once.first() { finished.resume(returning: nil) }
            })
            lane.queue.async {
                let value = work()
                lane.leave()
                timeoutBox.item.cancel()
                if once.first() { finished.resume(returning: value) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: timeoutBox.item)
        }
    }

    private nonisolated static let asciiSeparatorTable: [Bool] = {
        var table = [Bool](repeating: true, count: 256)
        for byte in "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-.%".utf8 {
            table[Int(byte)] = false
        }
        return table
    }()

    struct CompiledURLFilter: Sendable {
        let raw: String
        let caseSensitive: Bool
        let domainAnchor: Bool
        let startAnchor: Bool
        let endAnchor: Bool
        let isASCII: Bool
        let asciiPattern: [UInt8]
        let scalarPattern: [Unicode.Scalar]
        let hasWildcard: Bool
        let hasSeparator: Bool

        nonisolated init(_ raw: String, caseSensitive: Bool) {
            self.raw = raw
            self.caseSensitive = caseSensitive
            let normalized = caseSensitive ? raw : raw.lowercased()
            var scalars = Array(normalized.unicodeScalars)
            var dAnchor = false
            var sAnchor = false
            var eAnchor = false
            if scalars.count >= 2, scalars[0] == "|", scalars[1] == "|" {
                dAnchor = true
                scalars.removeFirst(2)
            } else if scalars.first == "|" {
                sAnchor = true
                scalars.removeFirst()
            }
            if scalars.last == "|" {
                eAnchor = true
                scalars.removeLast()
            }
            self.domainAnchor = dAnchor
            self.startAnchor = sAnchor
            self.endAnchor = eAnchor
            let ascii = scalars.allSatisfy { $0.value < 128 }
            self.isASCII = ascii
            self.asciiPattern = ascii ? scalars.map { UInt8($0.value) } : []
            self.scalarPattern = scalars
            self.hasWildcard = scalars.contains("*")
            self.hasSeparator = scalars.contains("^")
        }

        nonisolated func matches(_ address: String, lowercasedASCII: [UInt8]?, rawASCII: [UInt8]?, deadline: Date) -> Bool? {
            guard raw.utf8.count <= 4096, address.utf8.count <= 8192, !ExtensionFetch.tooSlow("url:" + raw) else { return false }
            let started = Date()
            let found: Bool?
            if isASCII, let textBytes = caseSensitive ? rawASCII : lowercasedASCII {
                found = matchASCII(textBytes, deadline: deadline)
            } else {
                found = ExtensionFetch.urlFilterMatches(raw, address, caseSensitive: caseSensitive, deadline: deadline)
            }
            if Date().timeIntervalSince(started) > 0.02 { ExtensionFetch.markTooSlow("url:" + raw) }
            return found
        }

        nonisolated private func matchASCII(_ text: [UInt8], deadline: Date) -> Bool? {
            if !hasWildcard && !hasSeparator {
                return matchLiteralASCII(text)
            }
            let starts = asciiStarts(in: text)
            if starts.isEmpty { return false }
            for start in starts {
                guard let matched = wildcardASCII(asciiPattern, text, textStart: start < 0 ? 0 : start,
                                                  leadingStar: start < 0, toEnd: endAnchor, deadline: deadline)
                else { return nil }
                if matched { return true }
            }
            return false
        }

        nonisolated private func matchLiteralASCII(_ text: [UInt8]) -> Bool {
            let pLen = asciiPattern.count
            let tLen = text.count
            if pLen == 0 {
                if startAnchor && endAnchor { return tLen == 0 }
                return true
            }
            if startAnchor {
                if endAnchor { return tLen == pLen && text == asciiPattern }
                guard tLen >= pLen else { return false }
                for i in 0..<pLen where text[i] != asciiPattern[i] { return false }
                return true
            }
            if domainAnchor {
                let starts = asciiStarts(in: text)
                for start in starts {
                    if endAnchor {
                        guard tLen - start == pLen else { continue }
                    } else {
                        guard tLen - start >= pLen else { continue }
                    }
                    var ok = true
                    for i in 0..<pLen where text[start + i] != asciiPattern[i] { ok = false; break }
                    if ok { return true }
                }
                return false
            }
            if endAnchor {
                guard tLen >= pLen else { return false }
                let offset = tLen - pLen
                for i in 0..<pLen where text[offset + i] != asciiPattern[i] { return false }
                return true
            }
            guard tLen >= pLen else { return false }
            let firstByte = asciiPattern[0]
            let limit = tLen - pLen
            var pos = 0
            while pos <= limit {
                if text[pos] == firstByte {
                    var ok = true
                    for i in 1..<pLen where text[pos + i] != asciiPattern[i] { ok = false; break }
                    if ok { return true }
                }
                pos += 1
            }
            return false
        }

        nonisolated private func asciiStarts(in text: [UInt8]) -> [Int] {
            if domainAnchor {
                var colon: Int?
                let limit = max(text.count - 2, 0)
                var idx = 0
                while idx < limit {
                    if text[idx] == 58, text[idx + 1] == 47, text[idx + 2] == 47 {
                        colon = idx
                        break
                    }
                    idx += 1
                }
                guard let colon else { return [] }
                let hostStart = colon + 3
                var hostEnd = hostStart
                while hostEnd < text.count {
                    let b = text[hostEnd]
                    if b == 47 || b == 63 || b == 35 { break }
                    hostEnd += 1
                }
                var starts = [hostStart]
                for k in hostStart..<hostEnd where text[k] == 46 {
                    starts.append(k + 1)
                }
                return starts
            } else if startAnchor {
                return [0]
            } else {
                return [-1]
            }
        }

        nonisolated private func wildcardASCII(_ p: [UInt8], _ t: [UInt8], textStart: Int, leadingStar: Bool,
                                               toEnd: Bool, deadline: Date) -> Bool? {
            var i = 0, j = textStart, star = leadingStar ? -1 : Int.min, mark = textStart, steps = 0
            let sep = ExtensionFetch.asciiSeparatorTable
            while j < t.count {
                steps += 1
                if steps & 0xFFF == 0, Date() >= deadline { return nil }
                if i < p.count, p[i] == 42 { star = i; mark = j; i += 1; continue }
                if i < p.count, p[i] == 94 ? sep[Int(t[j])] : p[i] == t[j] { i += 1; j += 1; continue }
                if !toEnd, i == p.count { return true }
                if star >= -1 { i = star + 1; mark += 1; j = mark; continue }
                return false
            }
            while i < p.count, p[i] == 42 || p[i] == 94 { i += 1 }
            return i == p.count
        }
    }

    struct CompiledHeaderOp: Sendable {
        let name: String
        let lowerName: String
        let operation: String
        let value: String?
        let isLocalProtected: Bool
    }

    struct CompiledRule: Sendable {
        let id: Int
        let priority: Int
        let isAllow: Bool
        let requestMethods: Set<String>?
        let excludedRequestMethods: Set<String>?
        let requestDomains: [String]?
        let excludedRequestDomains: [String]?
        let urlFilter: CompiledURLFilter?
        let regexSource: String?
        let regex: NSRegularExpression?
        let needsSlowLane: Bool
        let headers: [CompiledHeaderOp]
    }

    struct CompiledHeaderRules: Sendable {
        nonisolated static let empty = CompiledHeaderRules(rules: [], byDomain: [:], global: [])

        let rules: [CompiledRule]
        let byDomain: [String: [Int]]
        let global: [Int]

        nonisolated var isEmpty: Bool { rules.isEmpty }

        nonisolated static func compile(_ rawRules: [[String: Any]]) -> CompiledHeaderRules {
            var compiledList: [CompiledRule] = []
            compiledList.reserveCapacity(rawRules.count)
            for rule in rawRules {
                guard let action = rule["action"] as? [String: Any],
                      let type = action["type"] as? String,
                      type == "modifyHeaders" || type == "allow"
                else { continue }
                let c = rule["condition"] as? [String: Any] ?? [:]
                if c["domainType"] != nil || c["initiatorDomains"] != nil || c["domains"] != nil { continue }
                let strings = { (key: String) in (c[key] as? [Any])?.compactMap { ($0 as? String)?.lowercased() } }
                let ints = { (key: String) in (c[key] as? [Any])?.compactMap { $0 as? Int } }
                if let types = strings("resourceTypes"), !types.contains("xmlhttprequest") { continue }
                if let types = strings("excludedResourceTypes"), types.contains("xmlhttprequest") { continue }
                if let tabs = ints("tabIds"), !tabs.contains(-1) { continue }
                if let tabs = ints("excludedTabIds"), tabs.contains(-1) { continue }

                let sensitive = c["isUrlFilterCaseSensitive"] as? Bool ?? false
                var compiledFilter: CompiledURLFilter?
                if let filter = c["urlFilter"] as? String {
                    guard filter.utf8.count <= 4096 else { continue }
                    compiledFilter = CompiledURLFilter(filter, caseSensitive: sensitive)
                }
                var regexSource: String?
                var compiledRegex: NSRegularExpression?
                if let source = c["regexFilter"] as? String {
                    guard let regex = ExtensionFetch.compiled(source, caseSensitive: sensitive) else { continue }
                    regexSource = source
                    compiledRegex = regex
                }

                let isAllow = type == "allow"
                var headerOps: [CompiledHeaderOp] = []
                if !isAllow {
                    for entry in (action["requestHeaders"] as? [[String: Any]]) ?? [] {
                        guard let name = entry["header"] as? String, ExtensionFetch.ruleMayChange(name),
                              let operation = entry["operation"] as? String,
                              operation == "set" || operation == "remove" || operation == "append"
                        else { continue }
                        let value = entry["value"] as? String
                        if operation != "remove" {
                            guard let value, !ExtensionFetch.breaksLine(value) else { continue }
                        }
                        let lower = name.lowercased()
                        let protected = lower == "origin" || lower.hasPrefix("sec-")
                        headerOps.append(CompiledHeaderOp(name: name, lowerName: lower, operation: operation,
                                                          value: value, isLocalProtected: protected))
                    }
                    if headerOps.isEmpty { continue }
                }

                let reqMethods = strings("requestMethods").map(Set.init)
                let excMethods = strings("excludedRequestMethods").map(Set.init)
                let reqDomains = strings("requestDomains")
                if let reqDomains, reqDomains.isEmpty { continue }
                let excDomains = strings("excludedRequestDomains")
                let needsSlow = compiledRegex != nil || (compiledFilter?.hasWildcard == true)

                compiledList.append(CompiledRule(
                    id: (rule["id"] as? Int) ?? 0,
                    priority: (rule["priority"] as? Int) ?? 1,
                    isAllow: isAllow,
                    requestMethods: reqMethods,
                    excludedRequestMethods: excMethods,
                    requestDomains: reqDomains,
                    excludedRequestDomains: excDomains,
                    urlFilter: compiledFilter,
                    regexSource: regexSource,
                    regex: compiledRegex,
                    needsSlowLane: needsSlow,
                    headers: headerOps
                ))
            }

            compiledList.sort {
                if $0.priority != $1.priority { return $0.priority > $1.priority }
                if $0.isAllow != $1.isAllow { return $0.isAllow }
                return $0.id < $1.id
            }

            var byDomain: [String: [Int]] = [:]
            var global: [Int] = []
            for (index, rule) in compiledList.enumerated() {
                if let domains = rule.requestDomains {
                    for domain in domains {
                        byDomain[domain, default: []].append(index)
                    }
                } else {
                    global.append(index)
                }
            }
            return CompiledHeaderRules(rules: compiledList, byDomain: byDomain, global: global)
        }

        nonisolated func candidatePlan(forHost host: String) -> (indices: [Int], needsSlowLane: Bool) {
            var indices = global
            var suffix = Substring(host)
            var matchedDomain = false
            while !suffix.isEmpty {
                if let bucket = byDomain[String(suffix)] {
                    matchedDomain = true
                    indices.append(contentsOf: bucket)
                }
                guard let dot = suffix.firstIndex(of: ".") else { break }
                suffix = suffix[suffix.index(after: dot)...]
            }
            if matchedDomain {
                indices.sort()
                if indices.count > 1 {
                    var write = 1
                    for read in 1..<indices.count where indices[read] != indices[write - 1] {
                        indices[write] = indices[read]
                        write += 1
                    }
                    indices.removeSubrange(write..<indices.count)
                }
            }
            var slow = false
            for idx in indices where rules[idx].needsSlowLane {
                slow = true
                break
            }
            return (indices, slow)
        }

        nonisolated func evaluate(url: URL, method: String, indices: [Int]? = nil, deadline: Date = .distantFuture) -> [HeaderChange]? {
            guard let host = url.host?.lowercased(), !host.isEmpty else { return [] }
            let candidateIndices = indices ?? candidatePlan(forHost: host).indices
            guard !candidateIndices.isEmpty else { return [] }

            let lowerMethod = method.lowercased()
            let address = url.absoluteString
            var rawASCII: [UInt8]?
            var lowerASCII: [UInt8]?
            var computedASCII = false
            func ensureASCII() {
                if computedASCII { return }
                computedASCII = true
                let utf8 = Array(address.utf8)
                if utf8.allSatisfy({ $0 < 128 }) {
                    rawASCII = utf8
                    lowerASCII = utf8.map { ($0 >= 65 && $0 <= 90) ? ($0 + 32) : $0 }
                }
            }

            let local = ExtensionFetch.loopback(url)
            var first: [String: String] = [:]
            var changes: [HeaderChange] = []

            for idx in candidateIndices {
                guard Date() < deadline else { return nil }
                let rule = rules[idx]
                if let methods = rule.requestMethods, !methods.contains(lowerMethod) { continue }
                if let excluded = rule.excludedRequestMethods, excluded.contains(lowerMethod) { continue }
                if let excludedDomains = rule.excludedRequestDomains,
                   excludedDomains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { continue }
                if let filter = rule.urlFilter {
                    if filter.isASCII { ensureASCII() }
                    guard let matched = filter.matches(address, lowercasedASCII: lowerASCII, rawASCII: rawASCII, deadline: deadline) else {
                        return nil
                    }
                    guard matched else { continue }
                }
                if let regex = rule.regex, let source = rule.regexSource {
                    guard address.utf16.count <= 2048, !ExtensionFetch.tooSlow(source) else { continue }
                    let started = Date()
                    guard let matched = ExtensionFetch.regexMatches(regex, address, deadline: deadline) else {
                        if Date().timeIntervalSince(started) > 0.02 { ExtensionFetch.markTooSlow(source) }
                        return nil
                    }
                    if Date().timeIntervalSince(started) > 0.02 { ExtensionFetch.markTooSlow(source) }
                    guard matched else { continue }
                }
                if rule.isAllow {
                    break
                }
                for op in rule.headers {
                    if local && op.isLocalProtected { continue }
                    if let decided = first[op.lowerName], decided != "append" || op.operation != "append" { continue }
                    if first[op.lowerName] == nil { first[op.lowerName] = op.operation }
                    changes.append(HeaderChange(name: op.name, operation: op.operation, value: op.value))
                }
            }
            guard Date() < deadline else { return nil }
            return changes
        }
    }

    /// Whether it may use declarativeNetRequest at all.
    static func mayUseHeaderRules(_ context: WKWebExtensionContext) -> Bool {
        [WKWebExtension.Permission.declarativeNetRequest, .declarativeNetRequestWithHostAccess].contains {
            let status = context.permissionStatus(for: $0)
            return status == .grantedExplicitly || status == .grantedImplicitly
        }
    }

    // MARK: - the request

    /// Headers the page may not set, as fetch forbids them; the browser
    /// sets its own.
    nonisolated static let forbidden: Set<String> = [
        "cookie", "cookie2", "host", "origin", "referer", "content-length", "connection", "keep-alive", "te", "trailer",
        "transfer-encoding", "upgrade", "via", "expect", "date", "dnt", "accept-encoding", "accept-charset",
        "access-control-request-headers", "access-control-request-method",
        "x-http-method", "x-http-method-override", "x-method-override",
    ]

    /// A method fetch may send: a token, and not one fetch forbids.
    nonisolated static func allowed(method: String) -> Bool {
        guard isToken(method) else { return false }
        let upper = method.uppercased()
        return upper != "CONNECT" && upper != "TRACE" && upper != "TRACK"
    }

    /// The page's headers that may go: none fetch forbids.
    nonisolated static func sendable(_ name: String) -> Bool {
        guard isToken(name) else { return false }
        let lower = name.lowercased()
        return !forbidden.contains(lower) && !lower.hasPrefix("sec-") && !lower.hasPrefix("proxy-")
    }

    /// Headers that follow a redirect to another origin: the CORS-safelisted
    /// ones, and the browser's own. Authorization and the page's custom
    /// headers stay with the origin they were meant for, as in Chrome.
    nonisolated static let followsAcrossOrigins: Set<String> = [
        "accept", "accept-language", "content-language", "content-type", "user-agent", "origin",
    ]

    nonisolated static func sameOrigin(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        return a.scheme?.lowercased() == b.scheme?.lowercased() && a.host?.lowercased() == b.host?.lowercased()
            && (a.port ?? defaultPort(a)) == (b.port ?? defaultPort(b))
    }

    /// Only TLS or a local development server can use the embedded XHR
    /// transport. A redirect must not downgrade an HTTPS request, even when
    /// the destination is local and granted: a 307/308 can keep the body.
    nonisolated static func allowsEmbeddedXHR(_ url: URL, from previous: URL? = nil) -> Bool {
        guard url.user == nil, url.password == nil else { return false }
        if url.scheme?.lowercased() == "https" { return true }
        return previous?.scheme?.lowercased() != "https" && loopback(url)
    }

    nonisolated private static func defaultPort(_ url: URL) -> Int { url.scheme?.lowercased() == "https" ? 443 : 80 }

    /// A redirect's next request: across origins, only what follows.
    nonisolated static func hop(_ next: URLRequest, from previous: URL?) -> URLRequest {
        guard !sameOrigin(previous, next.url) else { return next }
        var request = next
        for name in (next.allHTTPHeaderFields ?? [:]).keys where !followsAcrossOrigins.contains(name.lowercased()) {
            request.setValue(nil, forHTTPHeaderField: name)
        }
        // As in Chrome: once across origins, the request says it came from
        // no origin in particular.
        if next.value(forHTTPHeaderField: "Origin") != nil { request.setValue("null", forHTTPHeaderField: "Origin") }
        return request
    }

    nonisolated static func splitCompleteUTF8Prefix(_ data: Data) -> Int {
        let count = data.count
        guard count > 0 else { return 0 }
        return data.withUnsafeBytes { raw in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return count }
            let last = bytes[count - 1]
            if (last & 0x80) == 0 { return count }
            var cont = 0
            while cont < 3 && (count - 1 - cont) >= 0 && (bytes[count - 1 - cont] & 0xC0) == 0x80 {
                cont += 1
            }
            let leadIdx = count - 1 - cont
            guard leadIdx >= 0 else { return count }
            let lead = bytes[leadIdx]
            let expected: Int
            if lead >= 0xC2 && lead <= 0xDF { expected = 2 }
            else if lead >= 0xE0 && lead <= 0xEF { expected = 3 }
            else if lead >= 0xF0 && lead <= 0xF4 { expected = 4 }
            else { return count }
            let actual = cont + 1
            if actual < expected {
                return leadIdx
            }
            return count
        }
    }

    nonisolated static func isLikelyBinary(mimeType: String?) -> Bool {
        guard let mime = mimeType?.lowercased() else { return false }
        if mime.hasPrefix("image/") || mime.hasPrefix("audio/") || mime.hasPrefix("video/") || mime.hasPrefix("font/") {
            return true
        }
        return mime == "application/octet-stream" || mime == "application/wasm"
            || mime == "application/zip" || mime == "application/gzip" || mime == "application/pdf"
    }

    fileprivate struct StreamPayload: Sendable {
        let text: String?
        let base64: String?
        let isEnd: Bool
    }

    fileprivate final class StreamBuffer: @unchecked Sendable {
        private static let flushChunkSize = 256 * 1024
        private static let highWaterBytes = 2 * 1024 * 1024
        private static let lowWaterBytes = 512 * 1024

        private let lock = NSLock()
        private var headSent = false
        private var inFlight = false
        private var suspended = false
        private var completed = false
        private var closed = false
        private var preferBinary = false
        private var pending = Data()
        private weak var dataTask: URLSessionDataTask?
        private weak var owner: FetchTask?

        nonisolated init(owner: FetchTask) {
            self.owner = owner
        }

        nonisolated func markHeadSent(task: URLSessionDataTask, preferBinary: Bool) {
            var slice: (Data, Bool, Bool)?
            var sendEndOnly = false
            lock.lock()
            guard !closed else { lock.unlock(); return }
            self.dataTask = task
            self.headSent = true
            self.preferBinary = preferBinary
            if !inFlight {
                if !pending.isEmpty {
                    inFlight = true
                    slice = popChunkLocked()
                } else if completed {
                    closed = true
                    sendEndOnly = true
                }
            }
            lock.unlock()

            if let slice {
                dispatchPayload(encodeSlice(slice.0, isFinal: slice.1, binaryHint: slice.2))
            } else if sendEndOnly {
                dispatchEndOnly()
            }
        }

        nonisolated func append(_ data: Data, task: URLSessionDataTask) {
            var shouldSuspend = false
            var slice: (Data, Bool, Bool)?
            lock.lock()
            guard !closed else { lock.unlock(); return }
            if dataTask == nil { dataTask = task }
            pending.append(data)
            if !suspended && pending.count >= Self.highWaterBytes {
                suspended = true
                shouldSuspend = true
            }
            if !inFlight && headSent {
                inFlight = true
                slice = popChunkLocked()
            }
            lock.unlock()

            if shouldSuspend {
                task.suspend()
            }
            if let slice {
                dispatchPayload(encodeSlice(slice.0, isFinal: slice.1, binaryHint: slice.2))
            }
        }

        nonisolated func complete(error: Error?) {
            var slice: (Data, Bool, Bool)?
            var sendEndOnly = false
            var sendError = false
            lock.lock()
            guard !closed else { lock.unlock(); return }
            if error != nil {
                closed = true
                pending.removeAll()
                dataTask = nil
                sendError = true
            } else {
                completed = true
                if !inFlight && headSent {
                    if !pending.isEmpty {
                        inFlight = true
                        slice = popChunkLocked()
                    } else {
                        closed = true
                        sendEndOnly = true
                    }
                }
            }
            lock.unlock()

            if sendError {
                dispatchError()
            } else if let slice {
                dispatchPayload(encodeSlice(slice.0, isFinal: slice.1, binaryHint: slice.2))
            } else if sendEndOnly {
                dispatchEndOnly()
            }
        }

        nonisolated func onSendComplete() {
            var taskToResume: URLSessionDataTask?
            var slice: (Data, Bool, Bool)?
            var sendEndOnly = false
            lock.lock()
            guard !closed else { lock.unlock(); return }
            if suspended && pending.count <= Self.lowWaterBytes {
                suspended = false
                taskToResume = dataTask
            }
            if !pending.isEmpty {
                slice = popChunkLocked()
            } else if completed {
                inFlight = false
                closed = true
                sendEndOnly = true
            } else {
                inFlight = false
            }
            lock.unlock()

            taskToResume?.resume()
            if let slice {
                dispatchPayload(encodeSlice(slice.0, isFinal: slice.1, binaryHint: slice.2))
            } else if sendEndOnly {
                dispatchEndOnly()
            }
        }

        nonisolated func stop() {
            lock.lock()
            closed = true
            pending.removeAll()
            dataTask = nil
            lock.unlock()
        }

        nonisolated private func popChunkLocked() -> (Data, Bool, Bool) {
            let available = pending.count
            var take = min(available, Self.flushChunkSize)
            let binaryHint = preferBinary
            let willComplete = completed && take == available
            if !willComplete && !binaryHint {
                let candidate = pending.prefix(take)
                let prefixLen = ExtensionFetch.splitCompleteUTF8Prefix(candidate)
                if prefixLen > 0 && prefixLen < take {
                    take = prefixLen
                }
            }
            let chunk: Data
            if take == available {
                chunk = pending
                pending = Data()
            } else {
                chunk = Data(pending.prefix(take))
                pending.removeFirst(take)
            }
            let isFinal = completed && pending.isEmpty
            if isFinal {
                closed = true
            }
            return (chunk, isFinal, binaryHint)
        }

        nonisolated private func encodeSlice(_ chunk: Data, isFinal: Bool, binaryHint: Bool) -> StreamPayload {
            if !binaryHint {
                if let text = String(data: chunk, encoding: .utf8) {
                    return StreamPayload(text: text, base64: nil, isEnd: isFinal)
                }
                lock.lock()
                preferBinary = true
                lock.unlock()
            }
            return StreamPayload(text: nil, base64: chunk.base64EncodedString(), isEnd: isFinal)
        }

        nonisolated private func dispatchPayload(_ payload: StreamPayload) {
            guard let owner else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    owner.deliverPayload(payload)
                }
            }
        }

        nonisolated private func dispatchEndOnly() {
            guard let owner else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    owner.deliverEndOnly()
                }
            }
        }

        nonisolated private func dispatchError() {
            guard let owner else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    owner.deliverError()
                }
            }
        }
    }

    @MainActor
    final class PortSession: NSObject {
        private let port: WKWebExtension.MessagePort
        private weak var context: WKWebExtensionContext?
        private let origin: String
        private var rulesVersion = 0
        private var compiledRules: CompiledHeaderRules = .empty
        private var tasks: [String: FetchTask] = [:]
        private var finishedIDs: [String] = []
        private var finishedSet: Set<String> = []
        private var legacyTask: FetchTask?
        private var disconnected = false
        var onEnd: (() -> Void)?

        init(port: WKWebExtension.MessagePort, context: WKWebExtensionContext) {
            self.port = port
            self.context = context
            self.origin = "\(Extensions.scheme)://\(context.uniqueIdentifier)"
            super.init()
            port.messageHandler = { [weak self] message, _ in
                MainActor.assumeIsolated { self?.take(message) }
            }
            port.disconnectHandler = { [weak self] _ in
                MainActor.assumeIsolated { self?.closeAll() }
            }
        }

        private func take(_ message: Any?) {
            guard !disconnected, let message = message as? [String: Any] else { return }
            if let word = message["__searchNative"] {
                if (word as? String) == "here?" { send(["__searchNative": "here"]) }
                return
            }
            if message["ping"] != nil {
                send(["ready": true])
                return
            }
            if let version = message["syncRules"] as? Int {
                if let context, ExtensionFetch.mayUseHeaderRules(context),
                   let rawRules = message["rules"] as? [[String: Any]] {
                    compiledRules = CompiledHeaderRules.compile(Array(rawRules.prefix(500)))
                    rulesVersion = version
                } else {
                    compiledRules = .empty
                    rulesVersion = version
                }
                send(["rulesSynced": version])
                return
            }
            if let cancelID = message["cancel"] as? String {
                tasks.removeValue(forKey: cancelID)?.cancel()
                return
            }
            guard let asked = message["fetch"] as? String else { return }
            let multiplexed = message["mux"] as? Bool == true
            if multiplexed {
                send(["id": asked, "accepted": asked])
                guard tasks[asked] == nil, !finishedSet.contains(asked) else { return }
                let rules = resolveRules(for: message)
                let task = FetchTask(id: asked, multiplexed: true, session: self, context: context, origin: origin, compiledRules: rules)
                tasks[asked] = task
                task.start(with: message)
            } else {
                send(["accepted": asked])
                guard legacyTask == nil else { return }
                let rules = resolveRules(for: message)
                let task = FetchTask(id: asked, multiplexed: false, session: self, context: context, origin: origin, compiledRules: rules)
                legacyTask = task
                task.start(with: message)
            }
        }

        private func resolveRules(for message: [String: Any]) -> CompiledHeaderRules {
            guard let context, ExtensionFetch.mayUseHeaderRules(context) else { return .empty }
            if let rawRules = message["headerRules"] as? [[String: Any]] {
                let compiled = CompiledHeaderRules.compile(Array(rawRules.prefix(500)))
                if let version = message["rulesVersion"] as? Int, version > 0 {
                    compiledRules = compiled
                    rulesVersion = version
                }
                return compiled
            }
            if let version = message["rulesVersion"] as? Int {
                if version == 0 { return .empty }
                if version == rulesVersion { return compiledRules }
            }
            return compiledRules
        }

        fileprivate func send(_ message: [String: Any], completion: (@Sendable () -> Void)? = nil) {
            guard !disconnected, !port.isDisconnected else {
                if let completion { completion() }
                return
            }
            if let completion {
                port.sendMessage(message) { _ in
                    completion()
                }
            } else {
                port.sendMessage(message, completionHandler: nil)
            }
        }

        fileprivate var isPortDisconnected: Bool {
            disconnected || port.isDisconnected
        }

        fileprivate func taskFinished(_ task: FetchTask) {
            if task.multiplexed {
                tasks.removeValue(forKey: task.id)
                if finishedSet.insert(task.id).inserted {
                    finishedIDs.append(task.id)
                    if finishedIDs.count > 128 {
                        let evicted = finishedIDs.removeFirst()
                        finishedSet.remove(evicted)
                    }
                }
            } else {
                if legacyTask === task {
                    legacyTask = nil
                }
                closeAll()
            }
        }

        private func closeAll() {
            guard !disconnected else { return }
            disconnected = true
            let activeTasks = Array(tasks.values)
            tasks.removeAll()
            for task in activeTasks {
                task.cancel()
            }
            legacyTask?.cancel()
            legacyTask = nil
            onEnd?()
        }
    }

    @MainActor
    final class FetchTask: NSObject {
        let id: String
        let multiplexed: Bool
        private weak var session: PortSession?
        private weak var context: WKWebExtensionContext?
        private let origin: String
        private let compiledRules: CompiledHeaderRules
        private var task: URLSessionDataTask?
        private var store: WKWebsiteDataStore?
        private var mode = "follow"
        private var xhr = false
        private var xhrAuthorization: String?
        private var tell: String?
        private var popup = false
        private var redirected = false
        private var stopped = false
        private var ended = false
        nonisolated(unsafe) fileprivate var streamBuffer: StreamBuffer!

        init(id: String, multiplexed: Bool, session: PortSession, context: WKWebExtensionContext?,
             origin: String, compiledRules: CompiledHeaderRules) {
            self.id = id
            self.multiplexed = multiplexed
            self.session = session
            self.context = context
            self.origin = origin
            self.compiledRules = compiledRules
            super.init()
            self.streamBuffer = StreamBuffer(owner: self)
        }

        private func permits(_ url: URL, in context: WKWebExtensionContext) -> Bool {
            context.isLoaded && (!xhr || ExtensionFetch.allowsEmbeddedXHR(url))
                && ExtensionFetch.granted(url, to: context, allowDeclaredLoopback: !xhr)
        }

        func start(with message: [String: Any]) {
            mode = message["redirect"] as? String ?? "follow"
            xhr = message["xhr"] as? Bool == true
            let method = message["method"] as? String ?? "GET"
            guard ExtensionFetch.allowed(method: method) else { return fail() }
            guard ExtensionFetch.on, let context,
                   let address = message["url"] as? String, let url = URL(string: address),
                   permits(url, in: context),
                  ["follow", "manual", "error"].contains(mode)
            else {
                ExtensionFetch.note(["pass": message["url"] as? String ?? "", "extension": context?.uniqueIdentifier ?? ""])
                return pass()
            }
            popup = message["popup"] as? Bool == true
            // An embedded XHR has no trusted frame-to-store association.
            // Never pick a store for it or use the worker's loopback exception.
            let store = xhr ? nil : ExtensionFetch.store(for: context, popup: popup)
            guard xhr || store != nil || ExtensionFetch.loopback(url) else {
                ExtensionFetch.note(["pass": address, "extension": context.uniqueIdentifier])
                return pass()
            }
            self.store = message["credentials"] as? String == "omit" ? nil : store
            var request = URLRequest(url: url)
            request.httpMethod = method
            for pair in message["headers"] as? [[String]] ?? [] where pair.count == 2 && ExtensionFetch.sendable(pair[0])
                && !ExtensionFetch.breaksLine(pair[1]) {
                request.addValue(pair[1], forHTTPHeaderField: pair[0])
            }
            request.setValue(origin, forHTTPHeaderField: "Origin")
            if let agent = message["userAgent"] as? String { request.setValue(agent, forHTTPHeaderField: "User-Agent") }
            if xhr && request.value(forHTTPHeaderField: "Authorization")?.isEmpty != false { return pass() }
            let bodyText = message["bodyText"] as? String
            let bodyBase64 = bodyText == nil ? (message["body"] as? String) : nil
            if context.hasPermission(.webRequest), let tell = message["tell"] as? String, ["sent", "headers", "extra"].contains(tell) {
                self.tell = tell
            }
            let unsigned = request
            Task { @MainActor in
                var request = unsigned
                if let bodyText {
                    if bodyText.utf8.count > 64 * 1024 {
                        request.httpBody = await Task.detached(priority: .userInitiated) { Data(bodyText.utf8) }.value
                    } else {
                        request.httpBody = Data(bodyText.utf8)
                    }
                } else if let bodyBase64 {
                    request.httpBody = await Task.detached(priority: .userInitiated) { Data(base64Encoded: bodyBase64) }.value
                }
                guard !self.ended else { return }
                await self.applyHeaderRules(to: &request)
                await self.sign(&request)
                guard !self.ended else { return }
                guard let context = self.context, self.permits(url, in: context) else { return self.fail() }
                if self.xhr { self.xhrAuthorization = request.value(forHTTPHeaderField: "Authorization") }
                self.tellSent(request)
                let urlSession = ExtensionFetch.sharedSession(for: Extensions.owner(of: context)?.profile ?? Profile.personalID, xhr: self.xhr)
                let dataTask = urlSession.dataTask(with: request)
                self.task = dataTask
                (self.xhr ? ExtensionFetch.xhrRouter : ExtensionFetch.router).register(self, for: dataTask)
                dataTask.resume()
            }
        }

        private func applyHeaderRules(to request: inout URLRequest) async {
            guard !compiledRules.isEmpty, let url = request.url, let host = url.host?.lowercased(), !host.isEmpty else { return }
            let plan = compiledRules.candidatePlan(forHost: host)
            guard !plan.indices.isEmpty else { return }
            let method = request.httpMethod ?? "GET"
            let changes: [HeaderChange]?
            if !plan.needsSlowLane {
                changes = compiledRules.evaluate(url: url, method: method, indices: plan.indices)
            } else {
                let rules = compiledRules
                let indices = plan.indices
                let deadline = Date().addingTimeInterval(0.05)
                changes = await ExtensionFetch.within(0.1, lane: context?.uniqueIdentifier ?? "") {
                    rules.evaluate(url: url, method: method, indices: indices, deadline: deadline)
                } ?? nil
            }
            guard let changes else {
                ExtensionFetch.note(["ruleHeadersTimedOut": url.absoluteString])
                if let context {
                    Extensions.owner(of: context)?.noteError("declarativeNetRequest: header rules took too long to match \(url.host ?? "") and weren't applied", for: context.uniqueIdentifier)
                }
                return
            }
            ExtensionFetch.apply(changes, to: &request)
            if !changes.isEmpty {
                ExtensionFetch.note(["ruleHeaders": changes.map { "\($0.operation) \($0.name)" }, "for": url.absoluteString])
            }
        }

        private func tellSent(_ request: URLRequest) {
            guard let tell, let url = request.url else { return }
            var headers: [[String]] = []
            if tell != "sent" {
                for (name, value) in request.allHTTPHeaderFields ?? [:] where tell == "extra" || name.lowercased() != "cookie" {
                    headers.append([name, value])
                }
            }
            post(["sent": ["url": url.absoluteString, "method": request.httpMethod ?? "GET", "headers": headers]])
        }

        private func sign(_ request: inout URLRequest) async {
            request.setValue(nil, forHTTPHeaderField: "Cookie")
            guard let url = request.url, let context, let store, ExtensionFetch.granted(url, to: context) else { return }
            let cookies = await ExtensionFetch.cookies(for: url, in: store)
            for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) { request.setValue(v, forHTTPHeaderField: k) }
            ExtensionFetch.note(["native": url.absoluteString, "method": request.httpMethod ?? "GET", "origin": origin,
                                 "extension": context.uniqueIdentifier, "cookies": cookies.map(\.name).sorted(),
                                 "store": Browsers.all.contains { $0.panelStore($0.spaceID) === store } ? "space" : "other",
                                 "popup": popup])
        }

        fileprivate func handleRedirect(response: HTTPURLResponse, newRequest request: URLRequest,
                                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard !ended else { completionHandler(nil); return }
            let handler = completionHandler
            Task { @MainActor in
                if let store = self.store { await ExtensionFetch.keep(response, in: store, for: self.context) }
                guard !self.ended else { return handler(nil) }
                guard self.mode == "follow" else {
                    self.stopped = true
                    if self.mode == "manual" {
                        self.post(["head": ["opaqueRedirect": true, "url": response.url?.absoluteString ?? ""]])
                        self.finish()
                    } else {
                        self.fail()
                    }
                    return handler(nil)
                }
                guard let next = request.url, let context = self.context, self.permits(next, in: context),
                      !self.xhr || ExtensionFetch.allowsEmbeddedXHR(next, from: response.url) else {
                    ExtensionFetch.note(["redirectRefused": request.url?.absoluteString ?? ""])
                    self.stopped = true
                    self.fail()
                    return handler(nil)
                }
                var hop = ExtensionFetch.hop(request, from: response.url)
                // CFNetwork removes Authorization even on a same-origin
                // redirect. Restore only what we sent to that same origin.
                if self.xhr && ExtensionFetch.sameOrigin(response.url, next) {
                    hop.setValue(self.xhrAuthorization, forHTTPHeaderField: "Authorization")
                }
                await self.applyHeaderRules(to: &hop)
                await self.sign(&hop)
                guard !self.ended else { return handler(nil) }
                guard self.permits(next, in: context) else { self.fail(); return handler(nil) }
                if self.xhr { self.xhrAuthorization = hop.value(forHTTPHeaderField: "Authorization") }
                self.tellSent(hop)
                self.redirected = true
                handler(hop)
            }
        }

        fileprivate func handleResponse(_ response: URLResponse,
                                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard !ended, !stopped else { completionHandler(.cancel); return }
            let handler = completionHandler
            Task { @MainActor in
                guard !self.ended, !self.stopped else { return handler(.cancel) }
                guard let http = response as? HTTPURLResponse else { self.fail(); return handler(.cancel) }
                if let store = self.store { await ExtensionFetch.keep(http, in: store, for: self.context) }
                guard !self.ended, !self.stopped else { return handler(.cancel) }
                ExtensionFetch.note(["answered": http.url?.absoluteString ?? "", "status": http.statusCode])
                var headers: [[String]] = []
                for (k, v) in http.allHeaderFields {
                    guard let k = k as? String, let v = v as? String else { continue }
                    let lower = k.lowercased()
                    if lower == "set-cookie" || lower == "set-cookie2" || lower == "content-encoding" || lower == "content-length" { continue }
                    headers.append([k, v])
                }
                self.post(["head": ["status": http.statusCode, "statusText": HTTPURLResponse.localizedString(forStatusCode: http.statusCode),
                                    "headers": headers, "url": http.url?.absoluteString ?? "", "redirected": self.redirected]])
                if let dataTask = self.task {
                    self.streamBuffer.markHeadSent(task: dataTask, preferBinary: ExtensionFetch.isLikelyBinary(mimeType: http.mimeType))
                }
                handler(.allow)
            }
        }

        fileprivate func deliverPayload(_ payload: StreamPayload) {
            guard !ended, !stopped else { return }
            guard let session, !session.isPortDisconnected else {
                cancel()
                return
            }
            var message: [String: Any] = [:]
            if let text = payload.text {
                message["text"] = text
            } else if let base64 = payload.base64 {
                message["chunk"] = base64
            }
            if payload.isEnd {
                message["end"] = true
                post(message)
                finish()
                return
            }
            let buffer = streamBuffer!
            post(message) {
                ExtensionFetch.delegateQueue.addOperation {
                    buffer.onSendComplete()
                }
            }
        }

        fileprivate func deliverEndOnly() {
            guard !ended, !stopped else { return }
            post(["end": true])
            finish()
        }

        fileprivate func deliverError() {
            guard !ended else { return }
            fail()
        }

        private func pass() {
            post(["pass": true])
            finish()
        }

        private func post(_ message: [String: Any], completion: (@Sendable () -> Void)? = nil) {
            guard let session else { return }
            if multiplexed {
                var tagged = message
                tagged["id"] = id
                session.send(tagged, completion: completion)
            } else {
                session.send(message, completion: completion)
            }
        }

        private func fail() {
            post(["failed": true])
            finish()
        }

        func cancel() {
            finish()
        }

        private func finish() {
            guard !ended else { return }
            ended = true
            streamBuffer.stop()
            if let task {
                (xhr ? ExtensionFetch.xhrRouter : ExtensionFetch.router).unregister(task)
                task.cancel()
            }
            task = nil
            session?.taskFinished(self)
        }
    }
}
