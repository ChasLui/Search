import Darwin
import Foundation
import os

enum Registrable {
    private static let systemPublicSuffix: (@convention(c) (CFString) -> Bool)? = {
        guard let symbol = dlsym(dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_NOW), "_CFHostIsDomainTopLevel")
        else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (CFString) -> Bool).self)
    }()

    static let systemSuffix: (@Sendable (String) -> Bool)? = systemPublicSuffix.map { test in
        let fn: @Sendable (CFString) -> Bool = { test($0) }
        return { fn($0 as CFString) }
    }

    private static let cache = OSAllocatedUnfairLock<[String: String]>(initialState: [:])
    private static let cacheLimit = 4096

    static func systemDomain(of host: String) -> String {
        if let cached = cache.withLock({ $0[host] }) { return cached }
        let resolved = domain(of: host, isSuffix: systemSuffix)
        cache.withLock { store in
            if store.count >= cacheLimit { store.removeAll(keepingCapacity: true) }
            store[host] = resolved
        }
        return resolved
    }

    static func domain(of host: String, isSuffix: ((String) -> Bool)?) -> String {
        let lowered = asciiLowercasedIfNeeded(host)
        let utf8 = lowered.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end, utf8[start] == 0x2E { start = utf8.index(after: start) }
        while end > start {
            let prev = utf8.index(before: end)
            if utf8[prev] == 0x2E { end = prev } else { break }
        }
        let name = (start == utf8.startIndex && end == utf8.endIndex) ? lowered : String(lowered[start..<end])
        guard let isSuffix else { return name }

        let nameUTF8 = name.utf8
        var dotIndices: [String.UTF8View.Index] = []
        dotIndices.reserveCapacity(4)
        var hasColon = false
        var hasNonASCII = false
        var allASCIIDigitsAndDots = true
        var hasConsecutiveDots = false
        var prevWasDot = false
        var idx = nameUTF8.startIndex
        while idx < nameUTF8.endIndex {
            let b = nameUTF8[idx]
            if b == 0x2E {
                if prevWasDot { hasConsecutiveDots = true }
                dotIndices.append(idx)
                prevWasDot = true
            } else {
                prevWasDot = false
                if b == 0x3A { hasColon = true }
                if b >= 0x80 {
                    hasNonASCII = true
                    allASCIIDigitsAndDots = false
                } else if b < 0x30 || b > 0x39 {
                    allASCIIDigitsAndDots = false
                }
            }
            idx = nameUTF8.index(after: idx)
        }

        if dotIndices.isEmpty || hasColon { return name }
        if allASCIIDigitsAndDots { return name }
        if hasNonASCII || hasConsecutiveDots {
            let labels = name.split(separator: ".").map(String.init)
            let address = labels.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
            guard !address, labels.count > 1, !isSuffix(name) else { return name }
            for count in stride(from: labels.count - 1, through: 1, by: -1)
            where isSuffix(labels.suffix(count).joined(separator: ".")) {
                return labels.suffix(count + 1).joined(separator: ".")
            }
            return name
        }

        if isSuffix(name) { return name }
        for i in 0..<dotIndices.count {
            let suffixStart = nameUTF8.index(after: dotIndices[i])
            if isSuffix(String(name[suffixStart...])) {
                if i == 0 { return name }
                let domainStart = nameUTF8.index(after: dotIndices[i - 1])
                return String(name[domainStart...])
            }
        }
        return name
    }

    static func sameSite(_ one: String, _ other: String, isSuffix: ((String) -> Bool)?) -> Bool {
        if one == other { return true }
        let a = asciiLowercasedIfNeeded(one), b = asciiLowercasedIfNeeded(other)
        if a == b { return true }
        let left = domain(of: a, isSuffix: isSuffix)
        return left.utf8.contains(0x2E) && left == domain(of: b, isSuffix: isSuffix)
    }

    private static func asciiLowercasedIfNeeded(_ text: String) -> String {
        var needsLower = false
        for b in text.utf8 {
            if b >= 0x80 { return text.lowercased() }
            if b >= 0x41 && b <= 0x5A { needsLower = true }
        }
        return needsLower ? text.lowercased() : text
    }
}
