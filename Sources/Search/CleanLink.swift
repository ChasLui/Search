import AppKit

/// Copy Clean Link: an address without the parameters that only say where
/// a click came from (#594). A short list, kept on purpose: a parameter
/// that might do something for the page stays, unknown ones stay, and so do
/// the others' order, their encoding and the part after #. An address that
/// carries a signature is copied as it is, since taking anything out of it
/// would break it. Nothing is looked up: it all happens here, on the text.
enum CleanLink {
    /// Names that track and do nothing else, on any site. `utm_` covers
    /// every one of Google Analytics' campaign tags.
    static let tracking: Set<String> = [
        "fbclid", "gclid", "dclid", "gbraid", "wbraid", "msclkid", "yclid",
        "twclid", "ttclid", "mc_eid", "igshid", "igsh", "_hsenc", "_hsmi", "mkt_tok",
    ]

    /// Names that track on some sites and may mean something on others: a
    /// YouTube or Spotify share's `si` is who shared it.
    static let trackingOn: [String: Set<String>] = [
        "si": ["youtube.com", "youtu.be", "spotify.com"],
    ]

    /// A signed address: S3, Google Cloud, CloudFront and the like.
    static let signatures: Set<String> = [
        "x-amz-signature", "x-goog-signature", "signature", "sig",
    ]

    private static let trackingOnMatch: [String: [(exact: String, dot: String)]] = trackingOn.mapValues { sites in
        sites.map { ($0, "." + $0) }
    }

    static func clean(_ url: URL) -> URL {
        if url.baseURL == nil {
            let raw = url.absoluteString
            let utf8 = raw.utf8
            guard hasWebScheme(utf8) else { return url }
            var qIdx: String.UTF8View.Index?
            var hashIdx = utf8.endIndex
            var idx = utf8.startIndex
            while idx < utf8.endIndex {
                let b = utf8[idx]
                if b == 0x3F, qIdx == nil {
                    qIdx = idx
                } else if b == 0x23 {
                    hashIdx = idx
                    break
                }
                idx = utf8.index(after: idx)
            }
            guard let questionIndex = qIdx else { return url }
            let queryStart = utf8.index(after: questionIndex)
            guard queryStart < hashIdx else { return url }

            var hostCache: String?
            func resolvedHost() -> String {
                if let hostCache { return hostCache }
                let h = (url.host(percentEncoded: false) ?? "").lowercased()
                hostCache = h
                return h
            }

            var anyTracked = false
            var pStart = queryStart
            while true {
                var pEnd = pStart
                var eqIdx: String.UTF8View.Index?
                while pEnd < hashIdx, utf8[pEnd] != 0x26 {
                    if eqIdx == nil, utf8[pEnd] == 0x3D { eqIdx = pEnd }
                    pEnd = utf8.index(after: pEnd)
                }
                let nameEnd = eqIdx ?? pEnd
                let name = decodedParamName(raw, from: pStart, to: nameEnd)
                if signatures.contains(name) { return url }
                if !anyTracked && tracksParam(name, host: resolvedHost) { anyTracked = true }
                if pEnd == hashIdx { break }
                pStart = utf8.index(after: pEnd)
            }
            guard anyTracked else { return url }

            var kept: [Substring] = []
            pStart = queryStart
            while true {
                var pEnd = pStart
                var eqIdx: String.UTF8View.Index?
                while pEnd < hashIdx, utf8[pEnd] != 0x26 {
                    if eqIdx == nil, utf8[pEnd] == 0x3D { eqIdx = pEnd }
                    pEnd = utf8.index(after: pEnd)
                }
                let nameEnd = eqIdx ?? pEnd
                let name = decodedParamName(raw, from: pStart, to: nameEnd)
                if !tracksParam(name, host: resolvedHost) {
                    kept.append(raw[pStart..<pEnd])
                }
                if pEnd == hashIdx { break }
                pStart = utf8.index(after: pEnd)
            }
            var rebuilt = String()
            rebuilt.reserveCapacity(raw.utf8.count)
            rebuilt.append(contentsOf: raw[..<questionIndex])
            if !kept.isEmpty {
                rebuilt.append("?")
                for (i, piece) in kept.enumerated() {
                    if i > 0 { rebuilt.append("&") }
                    rebuilt.append(contentsOf: piece)
                }
            }
            if hashIdx < utf8.endIndex {
                rebuilt.append(contentsOf: raw[hashIdx...])
            }
            if let cleaned = URL(string: rebuilt) { return cleaned }
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = parts.percentEncodedQuery, !query.isEmpty
        else { return url }
        let host = (parts.host ?? "").lowercased()
        let pieces = query.split(separator: "&", omittingEmptySubsequences: false).map(String.init)
        let names = pieces.map { piece -> String in
            let raw = piece.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
            return (raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? raw).lowercased()
        }
        if names.contains(where: signatures.contains) { return url }
        let kept = zip(pieces, names).filter { !tracks($0.1, on: host) }.map(\.0)
        guard kept.count < pieces.count else { return url }
        parts.percentEncodedQuery = kept.isEmpty ? nil : kept.joined(separator: "&")
        return parts.url ?? url
    }

    private static func hasWebScheme(_ utf8: String.UTF8View) -> Bool {
        var idx = utf8.startIndex
        func nextLower() -> UInt8? {
            guard idx < utf8.endIndex else { return nil }
            let b = utf8[idx]
            idx = utf8.index(after: idx)
            return (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
        }
        guard nextLower() == 0x68, nextLower() == 0x74, nextLower() == 0x74, nextLower() == 0x70 else { return false }
        guard let fifth = nextLower() else { return false }
        if fifth == 0x3A { return true }
        return fifth == 0x73 && nextLower() == 0x3A
    }

    private static func decodedParamName(_ raw: String, from start: String.UTF8View.Index, to end: String.UTF8View.Index) -> String {
        let utf8 = raw.utf8
        var hasPlus = false
        var hasPercent = false
        var hasUpper = false
        var hasNonASCII = false
        var idx = start
        while idx < end {
            let b = utf8[idx]
            if b == 0x2B { hasPlus = true }
            else if b == 0x25 { hasPercent = true }
            else if b >= 0x41 && b <= 0x5A { hasUpper = true }
            else if b >= 0x80 { hasNonASCII = true }
            idx = utf8.index(after: idx)
        }
        let slice = String(raw[start..<end])
        if !hasPlus && !hasPercent {
            return (hasUpper || hasNonASCII) ? slice.lowercased() : slice
        }
        let spaced = hasPlus ? slice.replacingOccurrences(of: "+", with: " ") : slice
        let decoded = hasPercent ? (spaced.removingPercentEncoding ?? slice) : spaced
        return decoded.lowercased()
    }

    private static func tracksParam(_ name: String, host: () -> String) -> Bool {
        if name.hasPrefix("utm_") || tracking.contains(name) { return true }
        guard let sites = trackingOnMatch[name] else { return false }
        let h = host()
        return sites.contains { h == $0.exact || h.hasSuffix($0.dot) }
    }

    static func tracks(_ name: String, on host: String) -> Bool {
        if name.hasPrefix("utm_") || tracking.contains(name) { return true }
        guard let sites = trackingOnMatch[name] else { return false }
        return sites.contains { host == $0.exact || host.hasSuffix($0.dot) }
    }

    /// Into the clipboard, as Copy Address puts one there.
    static func copy(_ url: URL, to board: NSPasteboard = .general) {
        board.clearContents()
        board.setString(clean(url).absoluteString, forType: .string)
    }

    /// What WebKit's own Copy Link just put in the clipboard, cleaned. Its
    /// address is read from the clipboard because only WebKit knows which
    /// link the right-click was on. WebKit may write it a moment later, so
    /// this waits for the clipboard to change, for a second at most.
    @MainActor static func rewrite(_ board: NSPasteboard = .general, since count: Int, tries: Int = 20) {
        guard board.changeCount != count else {
            if tries > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { rewrite(board, since: count, tries: tries - 1) }
            }
            return
        }
        let text = board.string(forType: .URL) ?? board.string(forType: .string)
        guard let text, let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        copy(url, to: board)
    }
}
