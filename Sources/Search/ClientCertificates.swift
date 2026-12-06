import AppKit
import Security
import WebKit

// A site that asks who you are with a certificate rather than a password: a
// company's sign-in, a bank's, a government's. The certificate and its key
// are in your keychain; the site names the authorities it accepts, and you
// pick one of your identities issued by them, as Safari has you do.
//
// Nothing of yours is sent unless you chose it here, or set it yourself for
// that site in Keychain Access (an identity preference). A coding agent's
// tab never gets one. A private tab asks for itself, whatever was chosen
// elsewhere, and forgets its choice when it closes.

/// One of your identities, as the picker names it.
struct ClientIdentity {
    let identity: SecIdentity
    let certificate: SecCertificate
    let name: String
    let issuer: String
    let expires: Date?

    @MainActor var label: String {
        var text = name
        if !issuer.isEmpty {
            text += Language.shared.format("client_cert.issued_by", fallback: " — issued by %@", issuer)
        }
        if let expires {
            text += Language.shared.format("client_cert.expires", fallback: ", expires %@",
                                           expires.formatted(date: .abbreviated, time: .omitted))
        }
        return text
    }

    func same(as other: SecIdentity) -> Bool {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(other, &cert) == errSecSuccess, let cert else { return false }
        return SecCertificateCopyData(cert) as Data == SecCertificateCopyData(certificate) as Data
    }
}

/// A certificate question held for one tab and one site. Every challenge
/// from that site while it is open waits on the same answer — a page opens
/// several connections at once, and each asks — and each is answered exactly
/// once, whatever happens: chosen, cancelled, or let go with its tab.
@MainActor
final class CertificateAsk {
    let tab: Tab.ID
    let site: String
    private var replies: [(URLSession.AuthChallengeDisposition, URLCredential?) -> Void]
    /// The sheet, once it is up, so a tab going away can take it down.
    weak var alert: NSAlert?

    init(tab: Tab.ID, site: String, reply: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        self.tab = tab
        self.site = site
        self.replies = [reply]
    }

    var open: Bool { !replies.isEmpty }

    func join(_ reply: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        replies.append(reply)
    }

    func answer(_ disposition: URLSession.AuthChallengeDisposition, _ credential: URLCredential? = nil) {
        let waiting = replies
        replies = []
        waiting.forEach { $0(disposition, credential) }
    }

    /// Let go without a choice: nothing is sent.
    func drop() {
        // Answered first, so the sheet's own ending finds nothing to answer.
        answer(.useCredential, nil)
        if let alert, let sheet = alert.window.sheetParent {
            sheet.endSheet(alert.window, returnCode: .cancel)
        }
    }

    deinit {
        let waiting = replies
        waiting.forEach { $0(.useCredential, nil) }
    }
}

enum ClientCertificates {
    private struct CachedCredential {
        let credential: URLCredential
        let expires: Date?
        let builtAt: Date
    }

    private struct IssuerMatchKey: Hashable {
        let certDER: Data
        let issuers: [Data]
    }

    private static let cacheTTL: TimeInterval = 300
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var credentialCache: [Data: CachedCredential] = [:]
    nonisolated(unsafe) private static var validatedIssuers: [IssuerMatchKey: Date] = [:]
    private static let queue = DispatchQueue(label: "Search.ClientCertificates", qos: .userInitiated)
    @MainActor fileprivate static var inFlightLookups: [String: CertificateAsk] = [:]

    @MainActor static var chosen: [String: SecIdentity] = [:]
    @MainActor static var chosenInPrivate: [UUID: [String: SecIdentity]] = [:]

    /// A test run's picker: the identity at this index is chosen, or, nil,
    /// the picker is cancelled. Never a sheet on screen.
    @MainActor static var answerInTest: Int?
    /// What a test run's picker would have listed, each time it was asked.
    @MainActor static var askedInTest: [[String]] = []

    static func site(_ space: URLProtectionSpace) -> String {
        "\(space.host.lowercased()):\(space.port)"
    }

    @MainActor static func remembered(_ site: String, in webView: WKWebView) -> String {
        let store = webView.configuration.websiteDataStore.identifier?.uuidString ?? "default"
        return "\(store) \(site)"
    }

    @MainActor static func matching(_ issuers: [Data]?) -> [ClientIdentity] {
        matchingOffMain(issuers, defaultName: Language.shared.text("client_cert.certificate", fallback: "Certificate"))
    }

    static func matchingOffMain(_ issuers: [Data]?, defaultName: String) -> [ClientIdentity] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassIdentity,
            kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnRef: true,
        ]
        if let issuers, !issuers.isEmpty { query[kSecMatchIssuers] = issuers }
        var found: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess,
              let identities = found as? [SecIdentity] else { return [] }
        var seen = Set<Data>()
        return identities.compactMap { identity -> ClientIdentity? in
            var cert: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert,
                  seen.insert(SecCertificateCopyData(cert) as Data).inserted else { return nil }
            let (issuer, expires) = describe(cert)
            if let expires, expires < Date() { return nil }
            let name = SecCertificateCopySubjectSummary(cert) as String? ?? defaultName
            return ClientIdentity(identity: identity, certificate: cert, name: name, issuer: issuer, expires: expires)
        }
    }

    private static func certificateDER(of identity: SecIdentity) -> Data? {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { return nil }
        return SecCertificateCopyData(cert) as Data
    }

    static func cachedValidatedCredential(for identity: SecIdentity, issuers: [Data]?) -> URLCredential? {
        guard let der = certificateDER(of: identity) else { return nil }
        let now = Date()
        return cacheLock.withLock {
            guard let cached = credentialCache[der], now.timeIntervalSince(cached.builtAt) < cacheTTL else {
                return nil
            }
            if let expires = cached.expires, expires <= now {
                credentialCache.removeValue(forKey: der)
                return nil
            }
            let normalizedIssuers = issuers ?? []
            if !normalizedIssuers.isEmpty {
                let matchKey = IssuerMatchKey(certDER: der, issuers: normalizedIssuers)
                guard let validAt = validatedIssuers[matchKey], now.timeIntervalSince(validAt) < cacheTTL else {
                    return nil
                }
            }
            return cached.credential
        }
    }

    static func recordValidatedMatch(identity: SecIdentity, issuers: [Data]?) {
        guard let normalizedIssuers = issuers, !normalizedIssuers.isEmpty,
              let der = certificateDER(of: identity) else { return }
        let matchKey = IssuerMatchKey(certDER: der, issuers: normalizedIssuers)
        cacheLock.withLock {
            validatedIssuers[matchKey] = Date()
        }
    }

    static func cachedOrBuildCredential(_ identity: SecIdentity) -> URLCredential {
        let now = Date()
        let der = certificateDER(of: identity)
        if let der {
            if let cached = cacheLock.withLock({ () -> URLCredential? in
                guard let entry = credentialCache[der], now.timeIntervalSince(entry.builtAt) < cacheTTL else { return nil }
                if let expires = entry.expires, expires <= now {
                    credentialCache.removeValue(forKey: der)
                    return nil
                }
                return entry.credential
            }) {
                return cached
            }
        }
        var expires: Date?
        var cert: SecCertificate?
        if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert {
            expires = describe(cert).1
        }
        let built = credential(identity)
        if let der {
            cacheLock.withLock {
                credentialCache[der] = CachedCredential(credential: built, expires: expires, builtAt: now)
            }
        }
        return built
    }

    static func clearCachesForTest() {
        cacheLock.withLock {
            credentialCache.removeAll()
            validatedIssuers.removeAll()
        }
    }

    fileprivate static func runLookup(_ work: @escaping () -> Void) {
        queue.async(execute: work)
    }

    /// The identity you set for this site yourself (Keychain Access ›
    /// New Identity Preference), which Safari uses without asking.
    static func preferred(for space: URLProtectionSpace, issuers: [Data]?) -> SecIdentity? {
        let port = space.port == 443 || space.port == 0 ? "" : ":\(space.port)"
        let valid = (issuers?.isEmpty == false ? issuers : nil) as CFArray?
        for name in ["https://\(space.host)\(port)/", space.host] {
            if let identity = SecIdentityCopyPreferred(name as CFString, nil, valid) { return identity }
        }
        return nil
    }

    /// The answer the site gets: the identity, with the authorities between
    /// it and its root, for a server that doesn't keep them itself.
    static func credential(_ identity: SecIdentity) -> URLCredential {
        var cert: SecCertificate?
        var between: [SecCertificate] = []
        if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert {
            var trust: SecTrust?
            if SecTrustCreateWithCertificates(cert, SecPolicyCreateBasicX509(), &trust) == errSecSuccess, let trust {
                // Only what this Mac already has: never a fetch, on the main thread.
                SecTrustSetNetworkFetchAllowed(trust, false)
                _ = SecTrustEvaluateWithError(trust, nil)
                let chain = (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
                // Not the certificate itself (it goes as the identity), and
                // not a root, which the server has or doesn't.
                between = chain.dropFirst().filter { !selfSigned($0) }
            }
        }
        // Never kept by the network layer: what is remembered is kept here,
        // per space and site (a private tab: per tab), where an agent's never looks.
        return URLCredential(identity: identity, certificates: between.isEmpty ? nil : between, persistence: .none)
    }

    private static func selfSigned(_ cert: SecCertificate) -> Bool {
        let subject = SecCertificateCopyNormalizedSubjectSequence(cert) as Data?
        let issuer = SecCertificateCopyNormalizedIssuerSequence(cert) as Data?
        return subject != nil && subject == issuer
    }

    /// The issuer's common name and the date the certificate stops being valid.
    private static func describe(_ cert: SecCertificate) -> (String, Date?) {
        let keys = [kSecOIDX509V1IssuerName, kSecOIDX509V1ValidityNotAfter] as CFArray
        guard let values = SecCertificateCopyValues(cert, keys, nil) as? [CFString: Any] else { return ("", nil) }
        var issuer = ""
        if let entry = values[kSecOIDX509V1IssuerName] as? [CFString: Any],
           let parts = entry[kSecPropertyKeyValue] as? [[CFString: Any]] {
            let named = parts.first { ($0[kSecPropertyKeyLabel] as? String) == (kSecOIDCommonName as String) }
                ?? parts.first { ($0[kSecPropertyKeyLabel] as? String) == (kSecOIDOrganizationName as String) }
            issuer = named?[kSecPropertyKeyValue] as? String ?? ""
        }
        var expires: Date?
        if let entry = values[kSecOIDX509V1ValidityNotAfter] as? [CFString: Any],
           let seconds = (entry[kSecPropertyKeyValue] as? NSNumber)?.doubleValue {
            expires = Date(timeIntervalSinceReferenceDate: seconds)
        }
        return (issuer, expires)
    }
}

extension Browser {
    /// The tab a page belongs to, wherever it is shown: the row, put away, a
    /// peek, a little window.
    func certificateTab(for webView: WKWebView) -> Tab? {
        anyTab(for: webView) ?? (peekTab?.built === webView ? peekTab : nil)
            ?? LittleWindow.all.first { $0.tab.built === webView }?.tab
    }

    func clientCertificate(
        _ webView: WKWebView,
        _ challenge: URLAuthenticationChallenge,
        _ completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let space = challenge.protectionSpace
        guard let tab = certificateTab(for: webView) else {
            return completionHandler(.useCredential, nil)
        }
        if tab.agent {
            AgentControl.log.notice("a client certificate asked for in an agent's tab was refused")
            return completionHandler(.useCredential, nil)
        }
        let issuers = space.distinguishedNames
        let site = ClientCertificates.site(space)
        let key = ClientCertificates.remembered(site, in: webView)
        let remembers = !tab.shy
        let tabID = tab.id

        if let asking = certificateAsks.first(where: { $0.tab == tabID && $0.open }) {
            return asking.site == site ? asking.join(completionHandler) : completionHandler(.useCredential, nil)
        }

        let earlier = remembers ? ClientCertificates.chosen[key] : ClientCertificates.chosenInPrivate[tabID]?[site]
        if let earlier, let cached = ClientCertificates.cachedValidatedCredential(for: earlier, issuers: issuers) {
            return completionHandler(.useCredential, cached)
        }

        let lookupKey = "\(tabID.uuidString) \(site)"
        if let pending = ClientCertificates.inFlightLookups[lookupKey], pending.open {
            pending.join(completionHandler)
            return
        }

        let lookupAsk = CertificateAsk(tab: tabID, site: site, reply: completionHandler)
        ClientCertificates.inFlightLookups[lookupKey] = lookupAsk
        let defaultName = Language.shared.text("client_cert.certificate", fallback: "Certificate")
        let host = space.host

        ClientCertificates.runLookup { [weak self, weak webView, weak lookupAsk] in
            if let preferred = ClientCertificates.preferred(for: space, issuers: issuers) {
                let cred = ClientCertificates.cachedOrBuildCredential(preferred)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let ask = lookupAsk else { return }
                        if ClientCertificates.inFlightLookups[lookupKey] === ask {
                            ClientCertificates.inFlightLookups.removeValue(forKey: lookupKey)
                        }
                        if ask.open { ask.answer(.useCredential, cred) }
                    }
                }
                return
            }

            let found = ClientCertificates.matchingOffMain(issuers, defaultName: defaultName)
            if found.isEmpty {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let ask = lookupAsk else { return }
                        if ClientCertificates.inFlightLookups[lookupKey] === ask {
                            ClientCertificates.inFlightLookups.removeValue(forKey: lookupKey)
                        }
                        if ask.open { ask.answer(.performDefaultHandling, nil) }
                    }
                }
                return
            }

            if let earlier, found.contains(where: { $0.same(as: earlier) }) {
                let cred = ClientCertificates.cachedOrBuildCredential(earlier)
                ClientCertificates.recordValidatedMatch(identity: earlier, issuers: issuers)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let ask = lookupAsk else { return }
                        if ClientCertificates.inFlightLookups[lookupKey] === ask {
                            ClientCertificates.inFlightLookups.removeValue(forKey: lookupKey)
                        }
                        if ask.open { ask.answer(.useCredential, cred) }
                    }
                }
                return
            }

            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let ask = lookupAsk else { return }
                    if ClientCertificates.inFlightLookups[lookupKey] === ask {
                        ClientCertificates.inFlightLookups.removeValue(forKey: lookupKey)
                    }
                    guard ask.open else { return }
                    guard let self, let webView, self.certificateTab(for: webView)?.id == tabID else {
                        ask.answer(.useCredential, nil)
                        return
                    }
                    if self.certificateDeclined.contains(tabID) {
                        ask.answer(.useCredential, nil)
                        return
                    }
                    if let asking = self.certificateAsks.first(where: { $0.tab == tabID && $0.open }) {
                        if asking.site == site {
                            asking.join { disposition, cred in ask.answer(disposition, cred) }
                        } else {
                            ask.answer(.useCredential, nil)
                        }
                        return
                    }
                    self.certificateAsks.append(ask)
                    let finish: (ClientIdentity?, Bool) -> Void = { [weak self, weak ask] picked, refused in
                        guard let self, let ask, ask.open else { return }
                        self.certificateAsks.removeAll { $0 === ask }
                        guard let picked else {
                            if refused { self.certificateDeclined.insert(tabID) }
                            return ask.answer(.useCredential, nil)
                        }
                        if remembers { ClientCertificates.chosen[key] = picked.identity }
                        else { ClientCertificates.chosenInPrivate[tabID, default: [:]][site] = picked.identity }
                        let identity = picked.identity
                        ClientCertificates.runLookup {
                            let cred = ClientCertificates.cachedOrBuildCredential(identity)
                            ClientCertificates.recordValidatedMatch(identity: identity, issuers: issuers)
                            DispatchQueue.main.async {
                                MainActor.assumeIsolated {
                                    if ask.open { ask.answer(.useCredential, cred) }
                                }
                            }
                        }
                    }
                    self.ask(from: webView, show: { [weak self, weak ask, weak webView] in
                        guard let self, let ask, ask.open, let webView else { return }
                        self.showCertificatePicker(ask, host: host, found: found, over: webView, finish: finish)
                    }, drop: { [weak self, weak ask] in
                        guard let ask else { return }
                        self?.certificateAsks.removeAll { $0 === ask }
                        ask.drop()
                    })
                }
            }
        }
    }

    private func showCertificatePicker(_ ask: CertificateAsk, host: String, found: [ClientIdentity],
                                       over webView: WKWebView, finish: @escaping (ClientIdentity?, Bool) -> Void) {
        if Store.testing {
            ClientCertificates.askedInTest.append(found.map { $0.label })
            let index = ClientCertificates.answerInTest
            return finish(index.flatMap { found.indices.contains($0) ? found[$0] : nil }, true)
        }
        // Another sheet already up on the window: this one would wait behind
        // it, out of reach of its tab closing, and come up later over
        // whatever is there then. Nothing is sent; the next load asks again.
        if Dialogs.window(for: webView)?.attachedSheet != nil {
            return finish(nil, false)
        }
        let alert = NSAlert()
        alert.messageText = Language.shared.format("client_cert.asks", fallback: "%@ asks for a certificate", host)
        alert.informativeText = Language.shared.text("client_cert.choose", fallback: "Choose the certificate to identify yourself to this site. It is sent only if you continue.")
        alert.addButton(withTitle: Language.shared.text("Continue", fallback: "Continue"))
        alert.addButton(withTitle: Language.shared.text("Cancel", fallback: "Cancel"))
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 360, height: 26), pullsDown: false)
        // Items made one by one, each tagged with its place: addItem(withTitle:)
        // drops a title already there, and two cards can hold certificates
        // named alike, so the picked row would name another certificate.
        for (index, identity) in found.enumerated() {
            let item = NSMenuItem(title: identity.label, action: nil, keyEquivalent: "")
            item.tag = index
            menu.menu?.addItem(item)
        }
        menu.selectItem(at: 0)
        alert.accessoryView = menu
        ask.alert = alert
        Dialogs.show(alert, over: webView) { answer in
            let index = menu.selectedItem?.tag ?? -1
            finish(answer == .alertFirstButtonReturn && found.indices.contains(index) ? found[index] : nil, true)
        }
    }

    /// A tab closed, put away or on another page: what it was asked is
    /// taken down and answered with nothing sent. What it cancelled stays
    /// cancelled until you go somewhere yourself (Tab.go, reload): a page
    /// sending itself on to another could otherwise ask again and again.
    /// A tab gone for good: what it cancelled, and a private tab's choices.
    func forgetCertificates(for tab: Tab.ID) {
        certificateDeclined.remove(tab)
        ClientCertificates.chosenInPrivate.removeValue(forKey: tab)
    }

    func dropCertificateAsks(for tab: Tab.ID) {
        let pendingKeys = ClientCertificates.inFlightLookups.compactMap { $0.value.tab == tab ? $0.key : nil }
        for key in pendingKeys {
            ClientCertificates.inFlightLookups.removeValue(forKey: key)?.drop()
        }
        let dropping = certificateAsks.filter { $0.tab == tab }
        guard !dropping.isEmpty else { return }
        certificateAsks.removeAll { $0.tab == tab }
        dropping.forEach { $0.drop() }
    }
}
