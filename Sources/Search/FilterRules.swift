import Foundation

enum FilterRules {
    typealias Rule = [String: Any]
    private static let chunkLimit = 150_000
    private static let maxChunks = 8
    private static let selectorsPerRule = 1_000
    private static let resourceTypes: [String: [String]] = [
        "script": ["script"], "image": ["image"], "stylesheet": ["style-sheet"],
        "font": ["font"], "media": ["media"], "xmlhttprequest": ["raw", "fetch"],
        "xhr": ["raw", "fetch"], "subdocument": ["child-document"], "popup": ["popup"],
        "websocket": ["websocket"], "other": ["other"], "ping": ["ping"],
    ]
    private static let unsupportedSelectors = [
        ":has-text(", ":contains(", ":matches-", ":upward(", ":xpath(",
        ":min-text-length(", ":watch-attr(", ":remove(", ":style(",
        ":nth-ancestor(", ":contains-", ":-abp-",
    ]
    private static let subsetRegex: NSRegularExpression = {
        let atom = #"(?:\\[\\./\[\]{}()*+?$^\-|]|[^\[\]\\(){}|^$*+?]|\[\^?(?:[A-Za-z0-9_.:/?=&%#@]|-)+\])"#
        let subset = #"^\^?(?:"# + atom + #"[?+*]?)+\$?$"#
        return try! NSRegularExpression(pattern: subset)
    }()

    private enum Kind: Int, CaseIterable {
        case generic, genericException, site, cosmeticException, block, exception

        var isException: Bool {
            self == .genericException || self == .cosmeticException || self == .exception
        }
    }

    private enum ActionKind: UInt8 {
        case block
        case ignorePreviousRules
        case cssDisplayNone
    }

    private enum LoadType: UInt8 {
        case firstParty
        case thirdParty
    }

    private struct CompactRule {
        var urlFilter: String
        var action: ActionKind
        var selector: String? = nil
        var loadType: LoadType? = nil
        var resourceTypes: [String]? = nil
        var ifDomain: [String]? = nil
        var unlessDomain: [String]? = nil
        var ifTopURL: [String]? = nil
        var urlFilterCaseSensitive: Bool = false
        var topURLCaseSensitive: Bool = false

        func toRule() -> Rule {
            var trigger: Rule = ["url-filter": urlFilter]
            if let loadType {
                trigger["load-type"] = [loadType == .firstParty ? "first-party" : "third-party"]
            }
            if let resourceTypes {
                trigger["resource-type"] = resourceTypes
            }
            if let ifDomain {
                trigger["if-domain"] = ifDomain
            }
            if let unlessDomain {
                trigger["unless-domain"] = unlessDomain
            }
            if let ifTopURL {
                trigger["if-top-url"] = ifTopURL
            }
            if urlFilterCaseSensitive {
                trigger["url-filter-is-case-sensitive"] = true
            }
            if topURLCaseSensitive {
                trigger["top-url-filter-is-case-sensitive"] = true
            }
            let actionDict: [String: String]
            switch action {
            case .block:
                actionDict = ["type": "block"]
            case .ignorePreviousRules:
                actionDict = ["type": "ignore-previous-rules"]
            case .cssDisplayNone:
                actionDict = ["type": "css-display-none", "selector": selector ?? ""]
            }
            return ["trigger": trigger, "action": actionDict]
        }

        func appendJSON(to out: inout [UInt8]) {
            switch action {
            case .block:
                out.append(contentsOf: #"{"action":{"type":"block"},"trigger":{"#.utf8)
            case .ignorePreviousRules:
                out.append(contentsOf: #"{"action":{"type":"ignore-previous-rules"},"trigger":{"#.utf8)
            case .cssDisplayNone:
                out.append(contentsOf: #"{"action":{"selector":"#.utf8)
                FilterRules.appendJSONString(selector ?? "", to: &out)
                out.append(contentsOf: #","type":"css-display-none"},"trigger":{"#.utf8)
            }
            var first = true
            if let ifDomain {
                if !first { out.append(0x2C) }
                first = false
                out.append(contentsOf: #""if-domain":"#.utf8)
                FilterRules.appendStringArray(ifDomain, to: &out)
            }
            if let ifTopURL {
                if !first { out.append(0x2C) }
                first = false
                out.append(contentsOf: #""if-top-url":"#.utf8)
                FilterRules.appendStringArray(ifTopURL, to: &out)
            }
            if let loadType {
                if !first { out.append(0x2C) }
                first = false
                if loadType == .firstParty {
                    out.append(contentsOf: #""load-type":["first-party"]"#.utf8)
                } else {
                    out.append(contentsOf: #""load-type":["third-party"]"#.utf8)
                }
            }
            if let resourceTypes {
                if !first { out.append(0x2C) }
                first = false
                out.append(contentsOf: #""resource-type":"#.utf8)
                FilterRules.appendStringArray(resourceTypes, to: &out)
            }
            if topURLCaseSensitive {
                if !first { out.append(0x2C) }
                first = false
                out.append(contentsOf: #""top-url-filter-is-case-sensitive":true"#.utf8)
            }
            if let unlessDomain {
                if !first { out.append(0x2C) }
                first = false
                out.append(contentsOf: #""unless-domain":"#.utf8)
                FilterRules.appendStringArray(unlessDomain, to: &out)
            }
            if !first { out.append(0x2C) }
            out.append(contentsOf: #""url-filter":"#.utf8)
            FilterRules.appendJSONString(urlFilter, to: &out)
            if urlFilterCaseSensitive {
                out.append(contentsOf: #","url-filter-is-case-sensitive":true"#.utf8)
            }
            out.append(0x7D)
            out.append(0x7D)
        }
    }

    private struct DomainFilter {
        var includes: [String]?
        var excludes: [String]?
    }

    static func convert(_ text: String) -> (chunks: [[Rule]], count: Int, skipped: Int, responses: FilterResponses) {
        let built = convertCompact([text])
        let chunks = built.chunks.map { chunk in
            var out: [Rule] = []
            out.reserveCapacity(chunk.count)
            for rule in chunk { out.append(rule.toRule()) }
            return out
        }
        return (chunks, built.count, built.skipped, built.responses)
    }

    static func convertToJSONChunks(_ texts: [String]) -> (chunks: [Data], count: Int, skipped: Int, responses: FilterResponses) {
        let built = convertCompact(texts)
        let chunks: [Data] = built.chunks.map { chunk in
            var bytes: [UInt8] = []
            bytes.reserveCapacity(chunk.count * 128 + 2)
            bytes.append(0x5B)
            for (index, rule) in chunk.enumerated() {
                if index > 0 { bytes.append(0x2C) }
                rule.appendJSON(to: &bytes)
            }
            bytes.append(0x5D)
            return Data(bytes)
        }
        return (chunks, built.count, built.skipped, built.responses)
    }

    private static func convertCompact(_ texts: [String]) -> (chunks: [[CompactRule]], count: Int, skipped: Int, responses: FilterResponses) {
        var groups = Array(repeating: [CompactRule](), count: Kind.allCases.count)
        var generic: [String] = []
        var count = 0
        var skipped = 0
        var exceptions = 0
        var deferred: [Substring] = []
        var responses = FilterResponses.Builder()
        let hasResponses = texts.contains { $0.contains("redirect=") || $0.contains("redirect-rule=") }

        for text in texts {
            forEachTrimmedLine(in: text) { line in
                if line.isEmpty { return }
                let firstByte = line.utf8.first!
                if firstByte == 0x21 { return }
                if firstByte == 0x5B && isAdblockHeader(line) { return }
                if firstByte == 0x40, line.utf8.count >= 2, line.utf8[line.utf8.index(after: line.utf8.startIndex)] == 0x40 {
                    if !isUnsupportedCosmetic(line), !containsDoubleHash(line),
                       let (kind, rules) = network(line), rules.count < chunkLimit - exceptions {
                        groups[kind.rawValue].append(contentsOf: rules)
                        exceptions += rules.count
                        if hasResponses, kind == .exception, let trigger = rules.first?.toRule()["trigger"] as? Rule {
                            responses.allow(String(line), trigger: trigger)
                        }
                    } else {
                        skipped += 1
                    }
                    return
                }
                if hasResponses, line.contains("$") { responses.consider(String(line)) }
                deferred.append(line)
            }
        }

        let capacity = chunkLimit - exceptions
        let limit = capacity * maxChunks
        for line in deferred {
            guard count < limit || (!generic.isEmpty && generic.count < selectorsPerRule) else {
                skipped += 1
                continue
            }
            if isUnsupportedCosmetic(line) {
                skipped += 1
            } else if let sep = doubleHashRange(in: line) {
                let sites = line[..<sep.lowerBound]
                let selectorSub = trimWhitespace(line[sep.upperBound...])
                let selector = String(selectorSub)
                guard supportedSelector(selector) else { skipped += 1; continue }
                if sites.isEmpty {
                    if generic.count == selectorsPerRule {
                        groups[Kind.generic.rawValue].append(cosmetic(generic.joined(separator: ", ")))
                        generic.removeAll(keepingCapacity: true)
                    }
                    if generic.isEmpty { count += 1 }
                    generic.append(selector)
                } else if count < limit, let domainFilter = domains(sites, separator: 0x2C) {
                    groups[Kind.site.rawValue].append(cosmetic(selector, domains: domainFilter))
                    count += 1
                } else {
                    skipped += 1
                }
            } else if let (kind, rules) = network(hasResponses ? responses.block(for: String(line))[...] : line),
                      rules.count <= limit - count {
                groups[kind.rawValue].append(contentsOf: rules)
                count += rules.count
                if hasResponses {
                    let block = responses.block(for: String(line))
                    responses.installed(String(line), pattern: networkParts(block[...]).pattern, rules: rules.map { $0.toRule() })
                }
            } else {
                skipped += 1
            }
        }
        if !generic.isEmpty {
            groups[Kind.generic.rawValue].append(cosmetic(generic.joined(separator: ", ")))
        }
        guard count + exceptions > 0 else { return ([], 0, skipped, FilterResponses()) }

        let chunkCount = max(1, (count + capacity - 1) / capacity)
        var offsets = Array(repeating: 0, count: groups.count)
        let chunks: [[CompactRule]] = (0..<chunkCount).map { _ in
            var available = capacity
            var chunk: [CompactRule] = []
            chunk.reserveCapacity(min(chunkLimit, count + exceptions))
            for kind in Kind.allCases {
                let index = kind.rawValue
                if kind.isException {
                    chunk.append(contentsOf: groups[index])
                } else {
                    let start = offsets[index]
                    let end = min(groups[index].count, start + available)
                    if start < end {
                        chunk.append(contentsOf: groups[index][start..<end])
                        offsets[index] = end
                        available -= end - start
                    }
                }
            }
            return chunk
        }
        let (installed, answered) = responses.finish()
        return (chunks, count + exceptions, skipped - answered, installed)
    }

    private static func forEachTrimmedLine(in text: String, _ body: (Substring) -> Void) {
        let utf8 = text.utf8
        var index = utf8.startIndex
        let end = utf8.endIndex
        while index < end {
            var lineEnd = index
            while lineEnd < end {
                let b = utf8[lineEnd]
                if b == 0x0A || b == 0x0D { break }
                lineEnd = utf8.index(after: lineEnd)
            }
            if lineEnd > index {
                let slice = trimWhitespace(text[index..<lineEnd])
                if !slice.isEmpty { body(slice) }
            }
            if lineEnd < end {
                let b = utf8[lineEnd]
                index = utf8.index(after: lineEnd)
                if b == 0x0D && index < end && utf8[index] == 0x0A {
                    index = utf8.index(after: index)
                }
            } else {
                break
            }
        }
    }

    private static func trimWhitespace(_ sub: Substring) -> Substring {
        let utf8 = sub.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 {
                start = utf8.index(after: start)
            } else if b >= 0x80 {
                return Substring(sub[start..<end].trimmingCharacters(in: .whitespaces))
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                end = prev
            } else if b >= 0x80 {
                return Substring(sub[start..<end].trimmingCharacters(in: .whitespaces))
            } else {
                break
            }
        }
        return sub[start..<end]
    }

    private static func isAdblockHeader(_ line: Substring) -> Bool {
        let utf8 = line.utf8
        guard utf8.count >= 8 else { return false }
        let target: [UInt8] = [0x5B, 0x61, 0x64, 0x62, 0x6C, 0x6F, 0x63, 0x6B]
        var idx = utf8.startIndex
        for expected in target {
            var b = utf8[idx]
            if b >= 0x41 && b <= 0x5A { b &+= 32 }
            if b != expected { return false }
            idx = utf8.index(after: idx)
        }
        return true
    }

    private static func containsDoubleHash(_ line: Substring) -> Bool {
        doubleHashRange(in: line) != nil
    }

    private static func doubleHashRange(in line: Substring) -> Range<String.Index>? {
        let utf8 = line.utf8
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            if utf8[idx] == 0x23 {
                let next = utf8.index(after: idx)
                if next < end && utf8[next] == 0x23 {
                    return idx..<utf8.index(after: next)
                }
            }
            idx = utf8.index(after: idx)
        }
        return nil
    }

    private static func isUnsupportedCosmetic(_ line: Substring) -> Bool {
        let utf8 = line.utf8
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            if utf8[idx] == 0x23 {
                let next = utf8.index(after: idx)
                guard next < end else { return false }
                let b1 = utf8[next]
                if b1 == 0x40 {
                    let third = utf8.index(after: next)
                    guard third < end else { return false }
                    let b2 = utf8[third]
                    if b2 == 0x23 { return true }
                    if b2 == 0x3F || b2 == 0x24 || b2 == 0x25 {
                        let fourth = utf8.index(after: third)
                        if fourth < end && utf8[fourth] == 0x23 { return true }
                    }
                } else if b1 == 0x3F || b1 == 0x24 || b1 == 0x25 {
                    let third = utf8.index(after: next)
                    if third < end && utf8[third] == 0x23 { return true }
                }
            }
            idx = utf8.index(after: idx)
        }
        return false
    }

    private static func supportedSelector(_ selector: String) -> Bool {
        guard !selector.isEmpty, !selector.hasPrefix("+js"), !selector.hasPrefix("^") else { return false }
        guard selector.utf8.contains(0x3A) else { return true }
        let lower = selector.lowercased()
        for token in unsupportedSelectors where lower.contains(token) {
            return false
        }
        return true
    }

    private static func cosmetic(_ selector: String, domains: DomainFilter? = nil) -> CompactRule {
        CompactRule(
            urlFilter: ".*",
            action: .cssDisplayNone,
            selector: selector,
            ifDomain: domains?.includes,
            unlessDomain: domains?.excludes
        )
    }

    private static func domains(_ text: Substring, separator: UInt8) -> DomainFilter? {
        var includes: [String] = []
        var excludes: [String] = []
        let utf8 = text.utf8
        var start = utf8.startIndex
        let end = utf8.endIndex
        while true {
            var sep = start
            while sep < end && utf8[sep] != separator {
                sep = utf8.index(after: sep)
            }
            var itemStart = start
            let negated = itemStart < sep && utf8[itemStart] == 0x7E
            if negated { itemStart = utf8.index(after: itemStart) }
            guard let host = normalizedValidDomain(text[itemStart..<sep]) else { return nil }
            if negated { excludes.append("*" + host) }
            else { includes.append("*" + host) }
            if sep == end { break }
            start = utf8.index(after: sep)
        }
        guard includes.isEmpty || excludes.isEmpty else { return nil }
        return includes.isEmpty
            ? DomainFilter(includes: nil, excludes: excludes)
            : DomainFilter(includes: includes, excludes: nil)
    }

    private static func normalizedValidDomain(_ host: Substring) -> String? {
        let utf8 = host.utf8
        guard !utf8.isEmpty, utf8.first != 0x2E, utf8.last != 0x2E else { return nil }
        var prevDot = false
        var hasUpper = false
        for b in utf8 {
            if b == 0x2E {
                if prevDot { return nil }
                prevDot = true
            } else {
                prevDot = false
                if b >= 0x41 && b <= 0x5A {
                    hasUpper = true
                } else if !((b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x5F) {
                    return nil
                }
            }
        }
        if !hasUpper { return String(host) }
        var lowered = [UInt8]()
        lowered.reserveCapacity(utf8.count)
        for b in utf8 {
            lowered.append(b >= 0x41 && b <= 0x5A ? b &+ 32 : b)
        }
        return String(decoding: lowered, as: UTF8.self)
    }

    private static func validDomainBytes(_ bytes: Substring.UTF8View, allowWildcard: Bool) -> Bool {
        guard !bytes.isEmpty, bytes.first != 0x2E, bytes.last != 0x2E else { return false }
        var prevDot = false
        var hasAlnum = false
        for b in bytes {
            if b == 0x2E {
                if prevDot { return false }
                prevDot = true
            } else {
                prevDot = false
                if (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39) {
                    hasAlnum = true
                } else if b == 0x2D || b == 0x5F {
                    continue
                } else if allowWildcard && b == 0x2A {
                    continue
                } else {
                    return false
                }
            }
        }
        return !allowWildcard || hasAlnum
    }

    private static func network(_ line: Substring) -> (Kind, [CompactRule])? {
        let exception = line.utf8.count >= 2
            && line.utf8[line.utf8.startIndex] == 0x40
            && line.utf8[line.utf8.index(after: line.utf8.startIndex)] == 0x40
        let filter = exception ? line.dropFirst(2) : line
        let filterUTF8 = filter.utf8
        var splitFrom = filterUTF8.startIndex
        if filterUTF8.first == 0x2F {
            var scan = filterUTF8.endIndex
            while scan > filterUTF8.startIndex {
                scan = filterUTF8.index(before: scan)
                if filterUTF8[scan] == 0x2F {
                    splitFrom = filterUTF8.index(after: scan)
                    break
                }
            }
        }
        var optionStart: String.Index?
        var idx = splitFrom
        while idx < filterUTF8.endIndex {
            if filterUTF8[idx] == 0x24 {
                optionStart = idx
                break
            }
            idx = filterUTF8.index(after: idx)
        }
        let pattern = filter[..<(optionStart ?? filter.endIndex)]
        guard let patterns = patterns(for: pattern, exception: exception) else { return nil }

        var loadType: LoadType?
        var ifDomain: [String]?
        var unlessDomain: [String]?
        var caseSensitive = false
        var types: Set<String> = []
        var scope: Kind?

        if let optionStart {
            let optSlice = filter[filterUTF8.index(after: optionStart)...]
            let optStr = optSlice.lowercased()
            for option in optStr.split(separator: ",", omittingEmptySubsequences: false) {
                switch option {
                case "third-party", "3p":
                    guard loadType == nil else { return nil }
                    loadType = .thirdParty
                case "~third-party", "1p":
                    guard loadType == nil else { return nil }
                    loadType = .firstParty
                case "match-case":
                    caseSensitive = true
                case "important":
                    break
                case "document", "elemhide", "generichide":
                    guard exception, scope == nil else { return nil }
                    scope = option == "document" ? .exception
                        : (option == "elemhide" ? .cosmeticException : .genericException)
                case let value where value.hasPrefix("domain="):
                    guard ifDomain == nil, unlessDomain == nil,
                          let parsed = domains(value.dropFirst(7), separator: 0x7C) else { return nil }
                    ifDomain = parsed.includes
                    unlessDomain = parsed.excludes
                default:
                    guard let mapped = resourceTypes[String(option)] else { return nil }
                    types.formUnion(mapped)
                }
            }
        }

        let actionKind: ActionKind = exception ? .ignorePreviousRules : .block
        if let scope {
            guard types.isEmpty, ifDomain == nil, unlessDomain == nil, loadType == nil else { return nil }
            return (scope, [CompactRule(
                urlFilter: ".*",
                action: actionKind,
                ifTopURL: patterns,
                topURLCaseSensitive: caseSensitive
            )])
        }
        let sortedTypes: [String]? = types.isEmpty ? nil : types.sorted()
        let kind: Kind = exception ? .exception : .block
        if patterns.count == 1 {
            return (kind, [CompactRule(
                urlFilter: patterns[0],
                action: actionKind,
                loadType: loadType,
                resourceTypes: sortedTypes,
                ifDomain: ifDomain,
                unlessDomain: unlessDomain,
                urlFilterCaseSensitive: caseSensitive
            )])
        }
        return (kind, patterns.map { pat in
            CompactRule(
                urlFilter: pat,
                action: actionKind,
                loadType: loadType,
                resourceTypes: sortedTypes,
                ifDomain: ifDomain,
                unlessDomain: unlessDomain,
                urlFilterCaseSensitive: caseSensitive
            )
        })
    }

    static func networkParts(_ filter: Substring) -> (pattern: Substring, options: [Substring]) {
        let regexEnd = filter.hasPrefix("/") ? filter.lastIndex(of: "/") : nil
        let splitFrom = regexEnd.map { filter.index(after: $0) } ?? filter.startIndex
        let optionStart = filter[splitFrom...].firstIndex(of: "$")
        let pattern = filter[..<(optionStart ?? filter.endIndex)]
        let options = optionStart.map { filter[filter.index(after: $0)...].lowercased()
            .split(separator: ",", omittingEmptySubsequences: false) } ?? []
        return (pattern, options)
    }

    static func validDomain(_ host: Substring) -> Bool {
        normalizedValidDomain(host) != nil
    }

    static func patterns(for filter: Substring, exception: Bool = false) -> [String]? {
        let utf8 = filter.utf8
        guard !utf8.isEmpty else { return nil }
        for b in utf8 {
            if b < 32 || b > 126 { return nil }
        }
        if utf8.count > 2, utf8.first == 0x2F, utf8.last == 0x2F {
            let regex = String(filter.dropFirst().dropLast())
            return supportedRegex(regex) ? [regex] : nil
        }
        var rest = filter
        var prefix = ""
        var hostLength = 0
        var domainOnly = false
        let restUTF8 = rest.utf8
        if restUTF8.count >= 2, restUTF8[restUTF8.startIndex] == 0x7C,
           restUTF8[restUTF8.index(after: restUTF8.startIndex)] == 0x7C {
            rest = rest.dropFirst(2)
            let rUTF8 = rest.utf8
            var hostEnd = rUTF8.startIndex
            while hostEnd < rUTF8.endIndex {
                let b = rUTF8[hostEnd]
                if (b >= 0x61 && b <= 0x7A) || (b >= 0x41 && b <= 0x5A) || (b >= 0x30 && b <= 0x39)
                    || b == 0x2E || b == 0x2D || b == 0x5F || b == 0x2A {
                    hostEnd = rUTF8.index(after: hostEnd)
                } else {
                    break
                }
            }
            let hostSlice = rest[..<hostEnd]
            guard validDomainBytes(hostSlice.utf8, allowWildcard: true) else { return nil }
            hostLength = hostSlice.utf8.count
            let afterHost = rest[hostEnd...]
            domainOnly = afterHost.utf8.count == 1 && afterHost.utf8.first == 0x5E
            prefix = domainOnly && !exception ? "^[a-z]+://([^/?#]*[.@])?" : "^[a-z][a-z0-9+.\\-]*://([^/?#@]+@)?([^/:?#@]+\\.)?"
        } else if restUTF8.first == 0x7C {
            rest = rest.dropFirst()
            prefix = "^"
        }
        let anchoredEnd = rest.utf8.last == 0x7C
        if anchoredEnd { rest = rest.dropLast() }
        guard !rest.utf8.isEmpty, !rest.utf8.contains(0x7C) else { return nil }
        let trailingSeparator = rest.utf8.last == 0x5E
        if trailingSeparator { rest = rest.dropLast() }
        var hasContent = false
        for b in rest.utf8 {
            if b != 0x2A && b != 0x5E {
                hasContent = true
                break
            }
        }
        guard hasContent else { return nil }
        let separator = "[^A-Za-z0-9_.%\\-]"
        var out: [UInt8] = []
        out.reserveCapacity(prefix.utf8.count + rest.utf8.count * 2 + 24)
        out.append(contentsOf: prefix.utf8)
        var wildcard = false
        var offset = 0
        for b in rest.utf8 {
            if b == 0x2A {
                if !wildcard {
                    if offset < hostLength {
                        out.append(contentsOf: "[^/:?#@]*".utf8)
                    } else {
                        out.append(0x2E)
                        out.append(0x2A)
                    }
                }
                wildcard = true
            } else if b == 0x5E {
                out.append(contentsOf: separator.utf8)
                wildcard = false
            } else {
                switch b {
                case 0x5C, 0x2E, 0x5B, 0x5D, 0x7B, 0x7D, 0x28, 0x29, 0x2B, 0x3F, 0x24:
                    out.append(0x5C)
                default:
                    break
                }
                out.append(b)
                wildcard = false
            }
            offset += 1
        }
        let pattern = String(decoding: out, as: UTF8.self)
        let end = anchoredEnd ? "$" : ""
        if domainOnly {
            return [pattern + (exception ? "(:[0-9]+)?[/?#]" : "[/:]")]
        }
        return trailingSeparator ? [pattern + separator + end, pattern + "$"] : [pattern + end]
    }

    private static func supportedRegex(_ regex: String) -> Bool {
        let count = regex.utf16.count
        guard regex.utf8.count <= 512,
              subsetRegex.firstMatch(in: regex, options: [], range: NSRange(location: 0, length: count)) != nil,
              let expression = try? NSRegularExpression(pattern: regex) else { return false }
        return expression.firstMatch(in: "", range: NSRange(location: 0, length: 0)) == nil
    }

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private static func appendStringArray(_ items: [String], to out: inout [UInt8]) {
        out.append(0x5B)
        for (index, item) in items.enumerated() {
            if index > 0 { out.append(0x2C) }
            appendJSONString(item, to: &out)
        }
        out.append(0x5D)
    }

    private static func appendJSONString(_ value: String, to out: inout [UInt8]) {
        out.append(0x22)
        for b in value.utf8 {
            switch b {
            case 0x22:
                out.append(0x5C); out.append(0x22)
            case 0x5C:
                out.append(0x5C); out.append(0x5C)
            case 0x2F:
                out.append(0x5C); out.append(0x2F)
            case 0x08:
                out.append(0x5C); out.append(0x62)
            case 0x0C:
                out.append(0x5C); out.append(0x66)
            case 0x0A:
                out.append(0x5C); out.append(0x6E)
            case 0x0D:
                out.append(0x5C); out.append(0x72)
            case 0x09:
                out.append(0x5C); out.append(0x74)
            case 0x00...0x1F:
                out.append(0x5C); out.append(0x75); out.append(0x30); out.append(0x30)
                out.append(hexDigits[Int(b >> 4)])
                out.append(hexDigits[Int(b & 0x0F)])
            default:
                out.append(b)
            }
        }
        out.append(0x22)
    }
}
