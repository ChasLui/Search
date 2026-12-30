import Foundation

// Typos in the address field: a word with a letter wrong, missing or
// swapped still finds what it meant (#762). Only a fallback, ranked below
// exact matches.
//
// Keep exact search and ASCII typos on bytes: this runs over the whole
// history on every key, and String's own search was several times slower.

enum Fuzzy {
    /// Prepared once per query. One letter can span several UTF-8 bytes,
    /// and swapping two such letters still costs just one edit.
    struct Word {
        let bytes: [UInt8]
        let letters: [Character]?

        var allowsTypo: Bool { (letters?.count ?? bytes.count) >= 4 }

        init(_ bytes: [UInt8]) {
            self.bytes = bytes
            letters = bytes.contains { $0 >= 0x80 } ? Array(String(decoding: bytes, as: UTF8.self)) : nil
        }
    }

    /// 1 if every word is in `text` as typed, 0 if one needed a typo
    /// forgiven, nil if one isn't there. Both are lowercased.
    static func match(_ typed: [Word], in text: String) -> Int? {
        var text = text
        return text.withUTF8 { match(typed, in: $0) }
    }

    static func match(_ typed: [Word], in text: UnsafeBufferPointer<UInt8>) -> Int? {
        var slipped = false
        for word in typed where !contains(text, word.bytes) {
            guard nearly(word, in: text) else { return nil }
            slipped = true
        }
        return slipped ? 0 : 1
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

    static func match(_ bytes: UnsafeBufferPointer<UInt8>, ranges: [Range<Int>],
                      in text: UnsafeBufferPointer<UInt8>) -> Int? {
        var slipped = false
        for range in ranges {
            let word = UnsafeBufferPointer(rebasing: bytes[range])
            if !contains(text, word) {
                guard nearly(word, in: text) else { return nil }
                slipped = true
            }
        }
        return slipped ? 0 : 1
    }

    static func allowedDistance(for count: Int) -> Int {
        count < 4 ? 0 : count < 8 ? 1 : 2
    }

    static func nearly(_ typed: [UInt8], in text: String) -> Bool {
        var text = text
        return text.withUTF8 { nearly(Word(typed), in: $0) }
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
        let typedCount = typed.count
        let wordCount = word.count
        let limit = min(typedCount, wordCount)
        var prefix = 0
        while prefix < limit && typed[prefix] == word[prefix] { prefix += 1 }
        if prefix == typedCount { return true }
        if prefix == limit { return wordCount == typedCount - 1 }
        let remaining = typedCount - prefix - 1
        if wordCount >= typedCount && equalRange(typed, prefix + 1, word, prefix + 1, remaining) { return true }
        if wordCount >= typedCount - 1 && equalRange(typed, prefix + 1, word, prefix, remaining) { return true }
        if wordCount >= typedCount + 1 && equalRange(typed, prefix, word, prefix + 1, typedCount - prefix) { return true }
        if prefix + 1 < typedCount, prefix + 1 < wordCount,
           typed[prefix] == word[prefix + 1], typed[prefix + 1] == word[prefix], wordCount >= typedCount {
            return equalRange(typed, prefix + 2, word, prefix + 2, typedCount - prefix - 2)
        }
        return false
    }

    private static func nearly(_ word: Word, in text: UnsafeBufferPointer<UInt8>) -> Bool {
        guard let letters = word.letters else {
            return nearly(word.bytes, in: text, inWord: inWord)
        }
        guard letters.count >= 4 else { return false }
        var range = text.indices
        if !letters[0].isASCII, !letters[1].isASCII {
            guard let first = text.firstIndex(where: { $0 >= 0x80 }),
                  let last = text.lastIndex(where: { $0 >= 0x80 }) else { return false }
            let start = text[..<first].lastIndex(of: 0x20) ?? 0
            let end = text[last...].firstIndex(of: 0x20).map { $0 + 1 } ?? text.count
            range = start..<end
        }
        let source = String(decoding: text[range], as: UTF8.self)
        guard source.contains(letters[0]) else { return false }
        let characters = Array(source)
        return characters.withUnsafeBufferPointer { buffer in
            nearly(letters, in: buffer) { $0.isLetter || $0.isNumber }
        }
    }

    static func nearly(_ typed: [UInt8], in text: UnsafeBufferPointer<UInt8>) -> Bool {
        typed.withUnsafeBufferPointer { nearly($0, in: text) }
    }

    static func nearly(_ typed: UnsafeBufferPointer<UInt8>, in text: UnsafeBufferPointer<UInt8>) -> Bool {
        let allowed = allowedDistance(for: typed.count)
        guard allowed > 0 else { return false }
        let minimumLength = max(2, typed.count - allowed)
        let first = typed[0]
        let second = typed[1]
        var start = 0
        while start < text.count {
            guard inWord(text[start]) else { start += 1; continue }
            var end = start + 1
            while end < text.count, inWord(text[end]) { end += 1 }
            let length = end - start
            if length >= minimumLength,
               text[start] == first || (text[start] == second && text[start + 1] == first) {
                let word = UnsafeBufferPointer(rebasing: text[start..<end])
                if nearlyWord(typed, word, allowed: allowed) { return true }
            }
            start = end
        }
        return false
    }

    private static func nearly(_ typed: [UInt8], in text: UnsafeBufferPointer<UInt8>,
                               inWord: (UInt8) -> Bool) -> Bool {
        let allowed = allowedDistance(for: typed.count)
        guard allowed > 0 else { return false }
        let minimumLength = max(2, typed.count - allowed)
        let first = typed[0]
        let second = typed[1]
        var start = 0
        while start < text.count {
            guard inWord(text[start]) else { start += 1; continue }
            var end = start + 1
            while end < text.count, inWord(text[end]) { end += 1 }
            let length = end - start
            if length >= minimumLength,
               text[start] == first || (text[start] == second && text[start + 1] == first) {
                let word = UnsafeBufferPointer(rebasing: text[start..<end])
                if nearlyWord(typed, word, allowed: allowed) { return true }
            }
            start = end
        }
        return false
    }

    private static func nearly<Letter: Equatable>(_ typed: [Letter], in text: UnsafeBufferPointer<Letter>,
                                                   inWord: (Letter) -> Bool) -> Bool {
        let allowed = typed.count < 4 ? 0 : typed.count < 8 ? 1 : 2
        guard allowed > 0 else { return false }
        let minimumLength = max(2, typed.count - allowed)
        let first = typed[0]
        let second = typed[1]
        let width = typed.count + allowed + 1
        var before = [Int](repeating: 0, count: width)
        var above = before
        var row = before
        var start = 0
        while start < text.count {
            guard inWord(text[start]) else { start += 1; continue }
            var end = start
            while end < text.count, inWord(text[end]) { end += 1 }
            defer { start = end }
            let word = UnsafeBufferPointer(rebasing: text[start..<end])
            guard word.count >= minimumLength,
                  word[0] == first || (word[0] == second && word[1] == first) else { continue }
            let columns = min(word.count, width - 1)
            for column in 0...columns { above[column] = column }
            var tooFar = false
            for index in 1...typed.count {
                row[0] = index
                var least = index
                let low = max(1, index - allowed)
                let high = min(columns, index + allowed)
                if low > 1 { row[low - 1] = allowed + 1 }
                if high < columns { row[high + 1] = allowed + 1 }
                for column in low...high {
                    var best = min(above[column] + 1, row[column - 1] + 1,
                                   above[column - 1] + (typed[index - 1] == word[column - 1] ? 0 : 1))
                    if index > 1, column > 1,
                       typed[index - 1] == word[column - 2], typed[index - 2] == word[column - 1] {
                        best = min(best, before[column - 2] + 1)
                    }
                    row[column] = best
                    least = min(least, best)
                }
                if least > allowed { tooFar = true; break }
                (before, above, row) = (above, row, before)
            }
            if !tooFar, above[(typed.count - allowed)...columns].contains(where: { $0 <= allowed }) { return true }
        }
        return false
    }
}
