import AppKit

// What you type has to be a place. There is no search here, so this either
// hands back a URL or hands back nothing — and nothing is worth saying out
// loud, because the alternative is a browser that silently does something else
// with your keystrokes.
enum Address {
    /// Schemes the window can show itself. Anything else typed with a scheme —
    /// mailto:, a custom app link — is somebody else's job and gets refused
    /// here rather than opening a blank tab.
    private static let ours: Set<String> = ["http", "https", "file", "about", "data", InternalPage.scheme]

    /// An address typed for another app, as Safari takes vnc://, ssh:// or
    /// slack:// from its field: written with a scheme the window can't show,
    /// that some app on this Mac other than Search opens. Typed by hand, so
    /// it goes to that app without a question; nothing a page asks for
    /// comes this way (see Browser.handOff). Nil for anything else, which
    /// then goes on as before: a search for what was typed.
    static func otherApp(from typed: String, opener: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" "), let split = text.range(of: "://") else { return nil }
        let scheme = text[..<split.lowerBound].lowercased()
        guard !ours.contains(scheme), !["javascript", "blob", "search"].contains(scheme),
              scheme.first?.isLetter == true,
              scheme.allSatisfy({ $0.isLetter || $0.isNumber || "+-.".contains($0) }),
              let url = URL(string: text), url.scheme?.lowercased() == scheme,
              let app = opener(url),
              Bundle(url: app)?.bundleIdentifier != Bundle.main.bundleIdentifier
        else { return nil }
        return url
    }

    /// Only committed navigation checks the disk; suggestions and dropped text never do.
    static func file(from typed: String) -> URL? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (text.hasPrefix("/") && !text.hasPrefix("//")) || text.hasPrefix("~/") else { return nil }
        let path = (text as NSString).expandingTildeInPath
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              attributes[.type] as? FileAttributeType == .typeRegular else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static let lanSuffixes: [(exact: String, dot: String)] =
        ["local", "lan", "home", "home.arpa", "localdomain", "internal"].map { ($0, "." + $0) }

    private enum HostKind {
        case invalid
        case local
        case remote
    }

    private static func hasASCIIPrefix(_ text: String, _ lower: StaticString) -> Bool {
        let t = text.utf8
        let pCount = lower.utf8CodeUnitCount
        guard t.count >= pCount else { return false }
        return lower.withUTF8Buffer { p in
            var idx = t.startIndex
            for i in 0..<pCount {
                let b = t[idx]
                let lb = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                if lb != p[i] { return false }
                idx = t.index(after: idx)
            }
            return true
        }
    }

    private static func trimmed(_ typed: String) -> String {
        let utf8 = typed.utf8
        guard let first = utf8.first, let last = utf8.last else { return typed }
        if first > 0x20 && first < 0x7F && last > 0x20 && last < 0x7F { return typed }
        return typed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func lowercasedHost(_ slice: Substring) -> String {
        var needsLower = false
        for b in slice.utf8 {
            if b >= 0x80 { return slice.lowercased() }
            if b >= 0x41 && b <= 0x5A { needsLower = true }
        }
        return needsLower ? slice.lowercased() : String(slice)
    }

    private static func findSchemeSeparator(_ text: String) -> String.UTF8View.Index? {
        let utf8 = text.utf8
        var idx = utf8.startIndex
        while idx < utf8.endIndex {
            if utf8[idx] == 0x3A {
                let n1 = utf8.index(after: idx)
                if n1 < utf8.endIndex, utf8[n1] == 0x2F {
                    let n2 = utf8.index(after: n1)
                    if n2 < utf8.endIndex, utf8[n2] == 0x2F {
                        return idx
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return nil
    }

    static func url(from typed: String) -> URL? {
        let text = trimmed(typed)
        guard !text.isEmpty, !text.utf8.contains(0x20) else { return nil }

        if let sep = findSchemeSeparator(text) {
            let scheme = lowercasedHost(text[..<sep])
            guard ours.contains(scheme) else { return nil }
            return URL(string: text)
        }
        if hasASCIIPrefix(text, "about:") || hasASCIIPrefix(text, "data:") {
            return URL(string: text)
        }

        let utf8 = text.utf8
        var headEnd = utf8.startIndex
        var firstColon: String.UTF8View.Index?
        while headEnd < utf8.endIndex {
            let b = utf8[headEnd]
            if b == 0x2F || b == 0x3F || b == 0x23 { break }
            if b == 0x40 { return nil }
            if b == 0x3A, firstColon == nil { firstColon = headEnd }
            headEnd = utf8.index(after: headEnd)
        }
        let head = text[..<headEnd]
        if head.hasPrefix("[::1]") { return URL(string: "http://" + text) }
        let hostSlice = firstColon.map { text[..<$0] } ?? head
        let host = lowercasedHost(hostSlice)
        switch classifyHost(host) {
        case .invalid: return nil
        case .local: return URL(string: "http://" + text)
        case .remote: return URL(string: "https://" + text)
        }
    }

    static func lanName(_ host: String) -> Bool {
        lanSuffixes.contains { host == $0.exact || host.hasSuffix($0.dot) }
    }

    private static func classifyHost(_ host: String) -> HostKind {
        if host == "localhost" { return .local }
        let utf8 = host.utf8
        guard !utf8.isEmpty else { return .invalid }

        var labelCount = 0
        var allIPv4 = true
        var o0: UInt8 = 0, o1: UInt8 = 0, o2: UInt8 = 0, o3: UInt8 = 0
        var allDomainLabels = true
        var lastLabelStart = utf8.startIndex
        var lastLabelHasNonASCII = false
        var lastLabelASCIILetters = true
        var lastLabelASCIICount = 0

        var start = utf8.startIndex
        while true {
            var end = start
            var labelHasNonASCII = false
            var labelAllASCIIDigits = true
            var labelAllASCIILetters = true
            var labelAllASCIIHostChars = true
            var ipv4Val = 0
            var byteCount = 0
            while end < utf8.endIndex, utf8[end] != 0x2E {
                let b = utf8[end]
                byteCount += 1
                if b >= 0x80 {
                    labelHasNonASCII = true
                    labelAllASCIIDigits = false
                    labelAllASCIILetters = false
                    labelAllASCIIHostChars = false
                } else {
                    if b >= 0x30 && b <= 0x39 {
                        labelAllASCIILetters = false
                        if labelAllASCIIDigits {
                            ipv4Val = ipv4Val * 10 + Int(b - 0x30)
                            if ipv4Val > 255 { labelAllASCIIDigits = false }
                        }
                    } else if b >= 0x61 && b <= 0x7A {
                        labelAllASCIIDigits = false
                    } else if b == 0x2D {
                        labelAllASCIIDigits = false
                        labelAllASCIILetters = false
                    } else {
                        labelAllASCIIDigits = false
                        labelAllASCIILetters = false
                        labelAllASCIIHostChars = false
                    }
                }
                end = utf8.index(after: end)
            }

            if byteCount == 0 {
                allIPv4 = false
                allDomainLabels = false
            } else {
                if allIPv4 {
                    if labelAllASCIIDigits && labelCount < 4 {
                        let v = UInt8(ipv4Val)
                        switch labelCount {
                        case 0: o0 = v
                        case 1: o1 = v
                        case 2: o2 = v
                        default: o3 = v
                        }
                    } else {
                        allIPv4 = false
                    }
                }
                if allDomainLabels {
                    let lastByte = utf8[utf8.index(before: end)]
                    if utf8[start] == 0x2D || lastByte == 0x2D {
                        allDomainLabels = false
                    } else if labelHasNonASCII {
                        let sub = host[start..<end]
                        if !sub.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) {
                            allDomainLabels = false
                        }
                    } else if !labelAllASCIIHostChars {
                        allDomainLabels = false
                    }
                }
            }

            lastLabelStart = start
            lastLabelHasNonASCII = labelHasNonASCII
            lastLabelASCIILetters = labelAllASCIILetters
            lastLabelASCIICount = byteCount
            labelCount += 1

            if end == utf8.endIndex { break }
            start = utf8.index(after: end)
        }

        if labelCount == 4 && allIPv4 {
            let local = host == "127.0.0.1"
                || host == "0.0.0.0"
                || o0 == 10
                || (o0 == 192 && o1 == 168)
                || (o0 == 172 && o1 >= 16 && o1 <= 31)
            return local ? .local : .remote
        }

        guard labelCount >= 2, allDomainLabels else { return .invalid }
        if lastLabelHasNonASCII {
            let tld = host[lastLabelStart...]
            guard tld.count >= 2, tld.allSatisfy(\.isLetter) else { return .invalid }
        } else {
            guard lastLabelASCIICount >= 2, lastLabelASCIILetters else { return .invalid }
        }

        let local = host.hasSuffix(".localhost") || lanName(host)
        return local ? .local : .remote
    }

    static func reachable(_ url: URL) -> URL? {
        guard url.host() == "0.0.0.0", ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        parts.host = "localhost"
        return parts.url
    }

    static func editable(_ page: URL) -> String {
        let full = page.absoluteString
        guard let scheme = page.scheme else { return full }
        let fullUTF8 = full.utf8
        let schemeCount = scheme.utf8.count
        guard fullUTF8.count >= schemeCount + 3 else { return full }
        var idx = fullUTF8.startIndex
        var schemeHadUpper = false
        for sb in scheme.utf8 {
            let fb = fullUTF8[idx]
            if fb >= 0x41 && fb <= 0x5A { schemeHadUpper = true }
            let lfb = (fb >= 0x41 && fb <= 0x5A) ? (fb | 0x20) : fb
            let lsb = (sb >= 0x41 && sb <= 0x5A) ? (sb | 0x20) : sb
            if lfb != lsb { return full }
            idx = fullUTF8.index(after: idx)
        }
        let c0 = idx
        let c1 = fullUTF8.index(after: c0)
        let c2 = fullUTF8.index(after: c1)
        guard fullUTF8[c0] == 0x3A, fullUTF8[c1] == 0x2F, fullUTF8[c2] == 0x2F else { return full }
        let shortStart = fullUTF8.index(after: c2)

        if !schemeHadUpper && (scheme == "https" || scheme == "http") {
            var cleanASCII = true
            var hasSchemeSep = false
            var firstSlash: String.UTF8View.Index?
            var hasQueryOrHash = false
            var headEnd = fullUTF8.endIndex
            var headHasAt = false
            var headFirstColon: String.UTF8View.Index?
            var scan = shortStart
            while scan < fullUTF8.endIndex {
                let b = fullUTF8[scan]
                if b <= 0x20 || b >= 0x7F { cleanASCII = false; break }
                if headEnd == fullUTF8.endIndex {
                    if b == 0x2F || b == 0x3F || b == 0x23 {
                        headEnd = scan
                    } else if b == 0x40 {
                        headHasAt = true
                    } else if b == 0x3A, headFirstColon == nil {
                        headFirstColon = scan
                    }
                }
                if b == 0x2F, firstSlash == nil { firstSlash = scan }
                if b == 0x3F || b == 0x23 { hasQueryOrHash = true }
                if b == 0x3A {
                    let n1 = fullUTF8.index(after: scan)
                    if n1 < fullUTF8.endIndex, fullUTF8[n1] == 0x2F {
                        let n2 = fullUTF8.index(after: n1)
                        if n2 < fullUTF8.endIndex, fullUTF8[n2] == 0x2F { hasSchemeSep = true }
                    }
                }
                scan = fullUTF8.index(after: scan)
            }
            if cleanASCII && !hasSchemeSep && !headHasAt && shortStart < fullUTF8.endIndex && fullUTF8[shortStart] != 0x5B {
                let shortSlice = full[shortStart...]
                let shortString = String(shortSlice)
                if !hasASCIIPrefix(shortString, "about:") && !hasASCIIPrefix(shortString, "data:") {
                    let hostSlice = headFirstColon.map { full[shortStart..<$0] } ?? full[shortStart..<headEnd]
                    let kind = classifyHost(lowercasedHost(hostSlice))
                    let matchesScheme = (scheme == "https" && kind == .remote) || (scheme == "http" && kind == .local)
                    if matchesScheme {
                        let lastIdx = fullUTF8.index(before: fullUTF8.endIndex)
                        if !hasQueryOrHash, firstSlash == lastIdx, fullUTF8[lastIdx] == 0x2F {
                            return String(full[shortStart..<lastIdx])
                        }
                        return shortString
                    }
                    return full
                }
            }
        }

        let short = String(full[shortStart...])
        if page.path() == "/", page.query() == nil, page.fragment() == nil, short.hasSuffix("/") {
            let bare = String(short.dropLast())
            if let back = url(from: bare), back.absoluteString == full || back.absoluteString + "/" == full {
                return bare
            }
        }
        if let back = url(from: short), back.absoluteString == full || back.absoluteString + "/" == full {
            return short
        }
        return full
    }

    static func copied(_ text: String, selection: NSRange, from page: URL?) -> String? {
        guard let page, text == editable(page), selection.location == 0,
              selection.length == (text as NSString).length else { return nil }
        return page.absoluteString
    }

    static func withoutWWW(_ address: String) -> String {
        hasASCIIPrefix(address, "www.") ? String(address.dropFirst(4)) : address
    }

    /// What the tab says before the page has told us its title: the address,
    /// with the parts nobody reads taken off.
    static func pretty(_ url: URL) -> String {
        guard let host = url.host() else { return url.absoluteString }
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = url.path()
        return path.isEmpty || path == "/" ? bare : bare + path
    }
}
