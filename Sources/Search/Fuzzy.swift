import Foundation

// Typos in the address field: a word with a letter wrong, missing or
// swapped still finds what it meant (#762). Only a fallback, ranked below
// exact matches.
//
// Works on bytes because it runs over the whole history on every key, and
// String's own search was several times slower.

enum Fuzzy {
    static func allowedDistance(for count: Int) -> Int {
        count < 4 ? 0 : count < 8 ? 1 : 2
    }

    static func match(_ typed: [[UInt8]], in text: String) -> Int? {
        var text = text
        return text.withUTF8 { match(typed, in: $0) }
    }

    static func match(_ typed: [[UInt8]], in text: UnsafeBufferPointer<UInt8>) -> Int? {
        var slipped = false
        for word in typed where !contains(text, word) {
            guard nearly(word, in: text) else { return nil }
            slipped = true
        }
        return slipped ? 0 : 1
    }

    static func match(_ bytes: UnsafeBufferPointer<UInt8>, ranges: [Range<Int>], in text: UnsafeBufferPointer<UInt8>) -> Int? {
        var slipped = false
        for r in ranges {
            let word = UnsafeBufferPointer(rebasing: bytes[r])
            if !contains(text, word) {
                guard nearly(word, in: text) else { return nil }
                slipped = true
            }
        }
        return slipped ? 0 : 1
    }

    static func nearly(_ typed: [UInt8], in text: String) -> Bool {
        var text = text
        return text.withUTF8 { nearly(typed, in: $0) }
    }

    static func abbreviates(_ typed: some StringProtocol, _ word: some StringProtocol) -> Bool {
        guard let first = typed.first, word.first == first else { return false }
        var rest = typed.dropFirst()[...]
        for letter in word.dropFirst() where letter == rest.first { rest = rest.dropFirst() }
        return rest.isEmpty
    }

    @inline(__always)
    static func contains(_ text: UnsafeBufferPointer<UInt8>, _ word: [UInt8]) -> Bool {
        word.withUnsafeBytes { memmem(text.baseAddress, text.count, $0.baseAddress, $0.count) != nil }
    }

    @inline(__always)
    static func contains(_ text: UnsafeBufferPointer<UInt8>, _ word: UnsafeBufferPointer<UInt8>) -> Bool {
        memmem(text.baseAddress, text.count, word.baseAddress, word.count) != nil
    }

    static func startsWord(_ word: [UInt8], in text: UnsafeBufferPointer<UInt8>) -> Bool {
        word.withUnsafeBufferPointer { startsWord($0, in: text) }
    }

    static func startsWord(_ word: UnsafeBufferPointer<UInt8>, in text: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let base = text.baseAddress, let wBase = word.baseAddress, !word.isEmpty, text.count >= word.count else { return false }
        let anywhere = !inWord(word[0])
        var from = 0
        while from < text.count, let hit = memmem(base + from, text.count - from, wBase, word.count) {
            let at = UnsafeRawPointer(base).distance(to: hit)
            if anywhere || at == 0 || !inWord(text[at - 1]) { return true }
            from = at + 1
        }
        return false
    }

    @inline(__always)
    static func inWord(_ byte: UInt8) -> Bool {
        byte >= 0x80 || (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x7A)
    }

    static func nearlyWord(_ typed: [UInt8], _ word: [UInt8], allowed: Int) -> Bool {
        typed.withUnsafeBufferPointer { t in
            word.withUnsafeBufferPointer { w in
                nearlyWord(t, w, allowed: allowed)
            }
        }
    }

    static func nearlyWord(_ typed: [UInt8], _ word: UnsafeBufferPointer<UInt8>, allowed: Int) -> Bool {
        typed.withUnsafeBufferPointer { nearlyWord($0, word, allowed: allowed) }
    }

    static func nearlyWord(_ typed: UnsafeBufferPointer<UInt8>, _ word: [UInt8], allowed: Int) -> Bool {
        word.withUnsafeBufferPointer { nearlyWord(typed, $0, allowed: allowed) }
    }

    static func nearlyWord(_ typed: UnsafeBufferPointer<UInt8>, _ word: UnsafeBufferPointer<UInt8>, allowed: Int) -> Bool {
        let m = typed.count
        let n = word.count
        guard allowed > 0, n >= 2, n >= m - allowed,
              word[0] == typed[0] || (word[0] == typed[1] && word[1] == typed[0])
        else { return false }

        if allowed == 1 {
            return nearlyWordOne(typed, word)
        }

        let width = m + allowed + 1
        let columns = min(n, width - 1)
        let cap = UInt8(allowed + 1)
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 3 * width) { buf in
            var before = buf.baseAddress!
            var above = before + width
            var row = above + width
            let initEnd = min(columns, allowed + 1)
            for j in 0...initEnd {
                above[j] = j <= Int(cap) ? UInt8(j) : cap
            }
            for i in 1...m {
                let lo = max(1, i - allowed)
                let hi = min(columns, i + allowed)
                if lo > hi { return false }
                let edge = lo == 1 ? (i <= Int(cap) ? UInt8(i) : cap) : cap
                row[lo - 1] = edge
                if hi < columns { row[hi + 1] = cap }
                var least = edge
                let ti = typed[i - 1]
                for j in lo...hi {
                    var best = above[j] &+ 1
                    let ins = row[j - 1] &+ 1
                    if ins < best { best = ins }
                    let sub = above[j - 1] &+ (ti == word[j - 1] ? 0 : 1)
                    if sub < best { best = sub }
                    if i > 1, j > 1, ti == word[j - 2], typed[i - 2] == word[j - 1] {
                        let tr = before[j - 2] &+ 1
                        if tr < best { best = tr }
                    }
                    if best > cap { best = cap }
                    row[j] = best
                    if best < least { least = best }
                }
                if least > UInt8(allowed) { return false }
                (before, above, row) = (above, row, before)
            }
            let finalLo = max(1, m - allowed)
            for j in finalLo...columns {
                if above[j] <= UInt8(allowed) { return true }
            }
            return false
        }
    }

    @inline(__always)
    private static func equalRange(_ a: UnsafeBufferPointer<UInt8>, _ aStart: Int, _ b: UnsafeBufferPointer<UInt8>, _ bStart: Int, _ count: Int) -> Bool {
        var i = 0
        while i < count {
            if a[aStart + i] != b[bStart + i] { return false }
            i += 1
        }
        return true
    }

    private static func nearlyWordOne(_ typed: UnsafeBufferPointer<UInt8>, _ word: UnsafeBufferPointer<UInt8>) -> Bool {
        let m = typed.count
        let n = word.count
        let limit = min(m, n)
        var k = 0
        while k < limit && typed[k] == word[k] { k += 1 }
        if k == m { return true }
        if k == limit { return n == m - 1 }
        let remAfterK = m - k - 1
        if n >= m && equalRange(typed, k + 1, word, k + 1, remAfterK) { return true }
        if n >= m - 1 && equalRange(typed, k + 1, word, k, remAfterK) { return true }
        if n >= m + 1 && equalRange(typed, k, word, k + 1, m - k) { return true }
        if k + 1 < m && k + 1 < n && typed[k] == word[k + 1] && typed[k + 1] == word[k] && n >= m {
            return equalRange(typed, k + 2, word, k + 2, m - k - 2)
        }
        return false
    }

    static func nearly(_ typed: [UInt8], in text: UnsafeBufferPointer<UInt8>) -> Bool {
        typed.withUnsafeBufferPointer { nearly($0, in: text) }
    }

    static func nearly(_ typed: UnsafeBufferPointer<UInt8>, in text: UnsafeBufferPointer<UInt8>) -> Bool {
        let allowed = allowedDistance(for: typed.count)
        guard allowed > 0 else { return false }
        let m = typed.count
        let minLen = max(2, m - allowed)
        let t0 = typed[0]
        let t1 = typed[1]
        var start = 0
        while start < text.count {
            guard inWord(text[start]) else { start += 1; continue }
            var end = start + 1
            while end < text.count, inWord(text[end]) { end += 1 }
            let len = end - start
            if len >= minLen,
               text[start] == t0 || (text[start] == t1 && text[start + 1] == t0) {
                let word = UnsafeBufferPointer(rebasing: text[start..<end])
                if nearlyWord(typed, word, allowed: allowed) { return true }
            }
            start = end
        }
        return false
    }
}
