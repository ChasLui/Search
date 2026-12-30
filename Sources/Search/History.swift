import Combine
import Foundation

// Where you have been, so the field can finish the address for you. Kept in one
// small file next to the app's own settings, written a moment after a visit
// rather than on every keystroke.

struct Suggestion: Identifiable, Equatable {
    /// What you could type to get here, kept reversible for completion.
    let key: String
    let title: String
    let url: URL
    let kind: Kind
    /// Set when this is a page you already have open somewhere.
    var tab: UUID?
    /// Set when that open page is a pin, for the row to say so.
    var pinned = false

    enum Kind: Equatable {
        /// A page that is open right now.
        case open
        /// Somewhere you have actually been.
        case visited
        /// One of your bookmarks, the window's profile's.
        case bookmark
        /// One of the well-known addresses the field knows from the start.
        case known
        /// Not a place at all — words, and an engine to ask.
        case search
        /// Words the engine itself suggested, from what was typed so far
        /// (Settings › General › Suggestions from your search engine).
        case suggested
        /// Words you searched a site in the field for before, read from
        /// this window's history (SiteSearch.pastSearches).
        case searched
        /// A page open on another device, through Sync with iCloud
        /// (ICloudSync.offers).
        case elsewhere
        /// Not a place either: something the app itself does.
        case command(AddressCommand)

        var isCommand: Bool { if case .command = self { return true }; return false }
        /// A page to go to, rather than words to search for or a command.
        var isPlace: Bool {
            switch self {
            case .open, .visited, .bookmark, .known, .searched, .elsewhere: return true
            case .search, .suggested, .command: return false
            }
        }
    }

    func canBePickedWhileTyping(_ typed: String, ending: String?) -> Bool {
        ending == nil && kind.isPlace && Address.url(from: typed) == nil
    }

    /// A command's row can read the same as the search for the same word
    /// ("Settings" typed with its capital), and two rows can't share a name.
    var id: String {
        if kind.isCommand { return "command " + key }
        // A tab's name can be exactly the words typed to find it, and two
        // open tabs can have the same title. A row is the tab it takes you
        // to, not those words (otherwise ForEach can draw a search twice).
        if case .open = kind, let tab { return "open " + tab.uuidString }
        if case .search = kind { return "search " + History.identity(for: url) + " " + key }
        if case .suggested = kind { return "suggested " + key }
        // By the page: the same words searched on two sites are two rows.
        if case .searched = kind { return "searched " + History.identity(for: url) }
        if case .visited = kind { return History.identity(for: url) }
        if case .bookmark = kind { return History.identity(for: url) }
        if case .elsewhere = kind { return "elsewhere " + History.identity(for: url) }
        return key
    }

    /// A command goes nowhere, but the field still needs *a* URL to carry;
    /// `take` and `submit` read the kind first and never follow this one.
    @MainActor
    static func command(_ command: AddressCommand) -> Suggestion {
        Suggestion(key: command.title, title: "", url: URL(string: "about:blank")!, kind: .command(command))
    }
}

private struct Visit: Codable, Sendable {
    var url: String
    var key: String
    var title: String
    var count: Int
    var last: Date
}

private struct PageText: Sendable {
    let address: String
    let searchable: String
    let host: String
    let homepage: Bool
    var findable: String
    let trail: [String]
    let hostEndByte: Int
    var titleByteCount: Int
    var weight = 0.0
    var visitCount = 0
}

private struct BitSet36: Sendable {
    static let capacity = 2304
    var w0: UInt64 = 0, w1: UInt64 = 0, w2: UInt64 = 0, w3: UInt64 = 0, w4: UInt64 = 0, w5: UInt64 = 0
    var w6: UInt64 = 0, w7: UInt64 = 0, w8: UInt64 = 0, w9: UInt64 = 0, w10: UInt64 = 0, w11: UInt64 = 0
    var w12: UInt64 = 0, w13: UInt64 = 0, w14: UInt64 = 0, w15: UInt64 = 0, w16: UInt64 = 0, w17: UInt64 = 0
    var w18: UInt64 = 0, w19: UInt64 = 0, w20: UInt64 = 0, w21: UInt64 = 0, w22: UInt64 = 0, w23: UInt64 = 0
    var w24: UInt64 = 0, w25: UInt64 = 0, w26: UInt64 = 0, w27: UInt64 = 0, w28: UInt64 = 0, w29: UInt64 = 0
    var w30: UInt64 = 0, w31: UInt64 = 0, w32: UInt64 = 0, w33: UInt64 = 0, w34: UInt64 = 0, w35: UInt64 = 0

    @inline(__always)
    var isEmpty: Bool {
        (w0 | w1 | w2 | w3 | w4 | w5 | w6 | w7 | w8 | w9 | w10 | w11 |
         w12 | w13 | w14 | w15 | w16 | w17 | w18 | w19 | w20 | w21 | w22 | w23 |
         w24 | w25 | w26 | w27 | w28 | w29 | w30 | w31 | w32 | w33 | w34 | w35) == 0
    }

    @inline(__always)
    mutating func set(_ bit: Int) {
        let mask = UInt64(1) &<< (bit & 63)
        switch bit >> 6 {
        case 0: w0 |= mask; case 1: w1 |= mask; case 2: w2 |= mask; case 3: w3 |= mask
        case 4: w4 |= mask; case 5: w5 |= mask; case 6: w6 |= mask; case 7: w7 |= mask
        case 8: w8 |= mask; case 9: w9 |= mask; case 10: w10 |= mask; case 11: w11 |= mask
        case 12: w12 |= mask; case 13: w13 |= mask; case 14: w14 |= mask; case 15: w15 |= mask
        case 16: w16 |= mask; case 17: w17 |= mask; case 18: w18 |= mask; case 19: w19 |= mask
        case 20: w20 |= mask; case 21: w21 |= mask; case 22: w22 |= mask; case 23: w23 |= mask
        case 24: w24 |= mask; case 25: w25 |= mask; case 26: w26 |= mask; case 27: w27 |= mask
        case 28: w28 |= mask; case 29: w29 |= mask; case 30: w30 |= mask; case 31: w31 |= mask
        case 32: w32 |= mask; case 33: w33 |= mask; case 34: w34 |= mask; default: w35 |= mask
        }
    }

    @inline(__always)
    mutating func clear(_ bit: Int) {
        let mask = ~(UInt64(1) &<< (bit & 63))
        switch bit >> 6 {
        case 0: w0 &= mask; case 1: w1 &= mask; case 2: w2 &= mask; case 3: w3 &= mask
        case 4: w4 &= mask; case 5: w5 &= mask; case 6: w6 &= mask; case 7: w7 &= mask
        case 8: w8 &= mask; case 9: w9 &= mask; case 10: w10 &= mask; case 11: w11 &= mask
        case 12: w12 &= mask; case 13: w13 &= mask; case 14: w14 &= mask; case 15: w15 &= mask
        case 16: w16 &= mask; case 17: w17 &= mask; case 18: w18 &= mask; case 19: w19 &= mask
        case 20: w20 &= mask; case 21: w21 &= mask; case 22: w22 &= mask; case 23: w23 &= mask
        case 24: w24 &= mask; case 25: w25 &= mask; case 26: w26 &= mask; case 27: w27 &= mask
        case 28: w28 &= mask; case 29: w29 &= mask; case 30: w30 &= mask; case 31: w31 &= mask
        case 32: w32 &= mask; case 33: w33 &= mask; case 34: w34 &= mask; default: w35 &= mask
        }
    }

    @inline(__always)
    mutating func formIntersection(_ o: BitSet36) {
        w0 &= o.w0; w1 &= o.w1; w2 &= o.w2; w3 &= o.w3; w4 &= o.w4; w5 &= o.w5
        w6 &= o.w6; w7 &= o.w7; w8 &= o.w8; w9 &= o.w9; w10 &= o.w10; w11 &= o.w11
        w12 &= o.w12; w13 &= o.w13; w14 &= o.w14; w15 &= o.w15; w16 &= o.w16; w17 &= o.w17
        w18 &= o.w18; w19 &= o.w19; w20 &= o.w20; w21 &= o.w21; w22 &= o.w22; w23 &= o.w23
        w24 &= o.w24; w25 &= o.w25; w26 &= o.w26; w27 &= o.w27; w28 &= o.w28; w29 &= o.w29
        w30 &= o.w30; w31 &= o.w31; w32 &= o.w32; w33 &= o.w33; w34 &= o.w34; w35 &= o.w35
    }

    @inline(__always)
    mutating func formUnion(_ o: BitSet36) {
        w0 |= o.w0; w1 |= o.w1; w2 |= o.w2; w3 |= o.w3; w4 |= o.w4; w5 |= o.w5
        w6 |= o.w6; w7 |= o.w7; w8 |= o.w8; w9 |= o.w9; w10 |= o.w10; w11 |= o.w11
        w12 |= o.w12; w13 |= o.w13; w14 |= o.w14; w15 |= o.w15; w16 |= o.w16; w17 |= o.w17
        w18 |= o.w18; w19 |= o.w19; w20 |= o.w20; w21 |= o.w21; w22 |= o.w22; w23 |= o.w23
        w24 |= o.w24; w25 |= o.w25; w26 |= o.w26; w27 |= o.w27; w28 |= o.w28; w29 |= o.w29
        w30 |= o.w30; w31 |= o.w31; w32 |= o.w32; w33 |= o.w33; w34 |= o.w34; w35 |= o.w35
    }

    @inline(__always)
    mutating func subtract(_ o: BitSet36) {
        w0 &= ~o.w0; w1 &= ~o.w1; w2 &= ~o.w2; w3 &= ~o.w3; w4 &= ~o.w4; w5 &= ~o.w5
        w6 &= ~o.w6; w7 &= ~o.w7; w8 &= ~o.w8; w9 &= ~o.w9; w10 &= ~o.w10; w11 &= ~o.w11
        w12 &= ~o.w12; w13 &= ~o.w13; w14 &= ~o.w14; w15 &= ~o.w15; w16 &= ~o.w16; w17 &= ~o.w17
        w18 &= ~o.w18; w19 &= ~o.w19; w20 &= ~o.w20; w21 &= ~o.w21; w22 &= ~o.w22; w23 &= ~o.w23
        w24 &= ~o.w24; w25 &= ~o.w25; w26 &= ~o.w26; w27 &= ~o.w27; w28 &= ~o.w28; w29 &= ~o.w29
        w30 &= ~o.w30; w31 &= ~o.w31; w32 &= ~o.w32; w33 &= ~o.w33; w34 &= ~o.w34; w35 &= ~o.w35
    }

    @inline(__always)
    func forEachBit(_ body: (Int) -> Void) {
        @inline(__always)
        func scan(_ word: UInt64, _ base: Int) {
            var w = word
            while w != 0 {
                body(base + w.trailingZeroBitCount)
                w &= w &- 1
            }
        }
        if w0 != 0 { scan(w0, 0) }; if w1 != 0 { scan(w1, 64) }; if w2 != 0 { scan(w2, 128) }
        if w3 != 0 { scan(w3, 192) }; if w4 != 0 { scan(w4, 256) }; if w5 != 0 { scan(w5, 320) }
        if w6 != 0 { scan(w6, 384) }; if w7 != 0 { scan(w7, 448) }; if w8 != 0 { scan(w8, 512) }
        if w9 != 0 { scan(w9, 576) }; if w10 != 0 { scan(w10, 640) }; if w11 != 0 { scan(w11, 704) }
        if w12 != 0 { scan(w12, 768) }; if w13 != 0 { scan(w13, 832) }; if w14 != 0 { scan(w14, 896) }
        if w15 != 0 { scan(w15, 960) }; if w16 != 0 { scan(w16, 1024) }; if w17 != 0 { scan(w17, 1088) }
        if w18 != 0 { scan(w18, 1152) }; if w19 != 0 { scan(w19, 1216) }; if w20 != 0 { scan(w20, 1280) }
        if w21 != 0 { scan(w21, 1344) }; if w22 != 0 { scan(w22, 1408) }; if w23 != 0 { scan(w23, 1472) }
        if w24 != 0 { scan(w24, 1536) }; if w25 != 0 { scan(w25, 1600) }; if w26 != 0 { scan(w26, 1664) }
        if w27 != 0 { scan(w27, 1728) }; if w28 != 0 { scan(w28, 1792) }; if w29 != 0 { scan(w29, 1856) }
        if w30 != 0 { scan(w30, 1920) }; if w31 != 0 { scan(w31, 1984) }; if w32 != 0 { scan(w32, 2048) }
        if w33 != 0 { scan(w33, 2112) }; if w34 != 0 { scan(w34, 2176) }; if w35 != 0 { scan(w35, 2240) }
    }
    @inline(__always)
    func forEachBitDescending(_ body: (Int) -> Void) {
        @inline(__always)
        func scan(_ word: UInt64, _ base: Int) {
            var w = word
            while w != 0 {
                let bit = 63 &- w.leadingZeroBitCount
                body(base + bit)
                w &= ~(UInt64(1) &<< bit)
            }
        }
        if w35 != 0 { scan(w35, 2240) }; if w34 != 0 { scan(w34, 2176) }; if w33 != 0 { scan(w33, 2112) }
        if w32 != 0 { scan(w32, 2048) }; if w31 != 0 { scan(w31, 1984) }; if w30 != 0 { scan(w30, 1920) }
        if w29 != 0 { scan(w29, 1856) }; if w28 != 0 { scan(w28, 1792) }; if w27 != 0 { scan(w27, 1728) }
        if w26 != 0 { scan(w26, 1664) }; if w25 != 0 { scan(w25, 1600) }; if w24 != 0 { scan(w24, 1536) }
        if w23 != 0 { scan(w23, 1472) }; if w22 != 0 { scan(w22, 1408) }; if w21 != 0 { scan(w21, 1344) }
        if w20 != 0 { scan(w20, 1280) }; if w19 != 0 { scan(w19, 1216) }; if w18 != 0 { scan(w18, 1152) }
        if w17 != 0 { scan(w17, 1088) }; if w16 != 0 { scan(w16, 1024) }; if w15 != 0 { scan(w15, 960) }
        if w14 != 0 { scan(w14, 896) }; if w13 != 0 { scan(w13, 832) }; if w12 != 0 { scan(w12, 768) }
        if w11 != 0 { scan(w11, 704) }; if w10 != 0 { scan(w10, 640) }; if w9 != 0 { scan(w9, 576) }
        if w8 != 0 { scan(w8, 512) }; if w7 != 0 { scan(w7, 448) }; if w6 != 0 { scan(w6, 384) }
        if w5 != 0 { scan(w5, 320) }; if w4 != 0 { scan(w4, 256) }; if w3 != 0 { scan(w3, 192) }
        if w2 != 0 { scan(w2, 128) }; if w1 != 0 { scan(w1, 64) }; if w0 != 0 { scan(w0, 0) }
    }
}

private struct HistorySearchIndex {
    struct Slot {
        var key: String
        var address: String
        var addressByteCount: Int
        var title: String
        var urlString: String
        var searchableUTF8: [UInt8]
        var findableUTF8: [UInt8]
        var hostEndByte: Int
        var titleByteCount: Int
        var trailLast: String
        var trailWeight: Double
        var alive: Bool
    }

    struct VocabBucket {
        var heads: [UInt32] = []
        var words: [[UInt8]] = []
        var slots: [BitSet36] = []
    }

    var slots: [Slot] = []
    var freeSlots: [Int] = []
    var slotByKey: [String: Int] = [:]
    var trailSlots: [String: [Int]] = [:]
    var overflow = false
    var allLive = BitSet36()
    var hostStartBits = [BitSet36](repeating: BitSet36(), count: 256)
    var trigrams: [UInt32: BitSet36] = [:]
    var vocabByFirstByte = [VocabBucket](repeating: VocabBucket(), count: 256)
    var vocabLookup: [[UInt8]: (bucket: Int, index: Int)] = [:]

    mutating func clear() {
        slots.removeAll(keepingCapacity: false)
        freeSlots.removeAll(keepingCapacity: false)
        slotByKey.removeAll(keepingCapacity: false)
        trailSlots.removeAll(keepingCapacity: false)
        overflow = false
        allLive = BitSet36()
        hostStartBits = [BitSet36](repeating: BitSet36(), count: 256)
        trigrams.removeAll(keepingCapacity: false)
        vocabByFirstByte = [VocabBucket](repeating: VocabBucket(), count: 256)
        vocabLookup.removeAll(keepingCapacity: false)
    }

    mutating func rebuild(visits: [String: Visit], pageText: [String: PageText], weights: [String: Double]) {
        clear()
        slots.reserveCapacity(pageText.count)
        slotByKey.reserveCapacity(pageText.count)
        for (key, text) in pageText {
            guard let visit = visits[key] else { continue }
            let last = text.trail.last ?? ""
            upsert(visit: visit, text: text, trailWeight: weights[last] ?? 0)
        }
    }

    @inline(__always)
    mutating func setTrailWeight(_ prefix: String, weight: Double) {
        guard let ids = trailSlots[prefix] else { return }
        for id in ids {
            slots[id].trailWeight = weight
        }
    }

    mutating func upsert(visit: Visit, text: PageText, trailWeight: Double) {
        if let id = slotByKey[visit.key] {
            if slots[id].address == text.address {
                slots[id].urlString = visit.url
                slots[id].trailWeight = trailWeight
                if slots[id].title != visit.title {
                    retitleSlot(id, title: visit.title, findable: text.findable, titleByteCount: text.titleByteCount)
                }
                return
            }
            remove(key: visit.key)
        }
        let id: Int
        if let reused = freeSlots.popLast() {
            id = reused
        } else {
            id = slots.count
        }
        let searchableUTF8 = Array(text.searchable.utf8)
        let findableUTF8 = Array(text.findable.utf8)
        let trailLast = text.trail.last ?? ""
        let slot = Slot(
            key: visit.key,
            address: text.address,
            addressByteCount: text.address.utf8.count,
            title: visit.title,
            urlString: visit.url,
            searchableUTF8: searchableUTF8,
            findableUTF8: findableUTF8,
            hostEndByte: text.hostEndByte,
            titleByteCount: text.titleByteCount,
            trailLast: trailLast,
            trailWeight: trailWeight,
            alive: true
        )
        if id == slots.count {
            slots.append(slot)
        } else {
            slots[id] = slot
        }
        slotByKey[visit.key] = id
        if !trailLast.isEmpty {
            trailSlots[trailLast, default: []].append(id)
        }
        if id >= BitSet36.capacity {
            overflow = true
            return
        }
        if !overflow {
            allLive.set(id)
            updateHostStarts(searchableUTF8, hostEndByte: text.hostEndByte, slot: id, add: true)
            addTrigrams(findableUTF8, slot: id)
            addVocab(findableUTF8, slot: id)
        }
    }

    mutating func retitle(key: String, title: String, findable: String, titleByteCount: Int) {
        guard let id = slotByKey[key] else { return }
        retitleSlot(id, title: title, findable: findable, titleByteCount: titleByteCount)
    }

    private mutating func retitleSlot(_ id: Int, title: String, findable: String, titleByteCount: Int) {
        if !overflow {
            let oldBytes = slots[id].findableUTF8
            let oldTitleEnd = slots[id].titleByteCount
            removeTrigramsRange(oldBytes, endByte: min(oldBytes.count, oldTitleEnd + 2), slot: id)
            removeVocabRange(oldBytes, endByte: min(oldBytes.count, oldTitleEnd), slot: id)
        }
        let newBytes = Array(findable.utf8)
        slots[id].title = title
        slots[id].findableUTF8 = newBytes
        slots[id].titleByteCount = titleByteCount
        if !overflow {
            addTrigrams(newBytes, slot: id)
            addVocab(newBytes, slot: id)
        }
    }

    mutating func remove(key: String) {
        guard let id = slotByKey.removeValue(forKey: key) else { return }
        let trailLast = slots[id].trailLast
        if !trailLast.isEmpty, var ids = trailSlots[trailLast] {
            if let pos = ids.firstIndex(of: id) { ids.remove(at: pos) }
            if ids.isEmpty { trailSlots.removeValue(forKey: trailLast) } else { trailSlots[trailLast] = ids }
        }
        if !overflow && id < BitSet36.capacity {
            allLive.clear(id)
            updateHostStarts(slots[id].searchableUTF8, hostEndByte: slots[id].hostEndByte, slot: id, add: false)
            removeTrigramsRange(slots[id].findableUTF8, endByte: slots[id].findableUTF8.count, slot: id)
            removeVocabRange(slots[id].findableUTF8, endByte: slots[id].findableUTF8.count, slot: id)
        }
        slots[id].alive = false
        slots[id].key = ""
        slots[id].address = ""
        slots[id].addressByteCount = 0
        slots[id].title = ""
        slots[id].urlString = ""
        slots[id].searchableUTF8 = []
        slots[id].findableUTF8 = []
        slots[id].trailLast = ""
        slots[id].trailWeight = 0
        freeSlots.append(id)
    }

    private mutating func updateHostStarts(_ bytes: [UInt8], hostEndByte: Int, slot: Int, add: Bool) {
        let limit = min(hostEndByte, bytes.count)
        var i = 0
        var prevWord = false
        while i < limit {
            let b = bytes[i]
            let isWord = Fuzzy.inWord(b)
            if isWord && !prevWord {
                if add { hostStartBits[Int(b)].set(slot) } else { hostStartBits[Int(b)].clear(slot) }
            }
            prevWord = isWord
            i += 1
        }
    }

    private mutating func addTrigrams(_ bytes: [UInt8], slot: Int) {
        let count = bytes.count
        guard count >= 3 else { return }
        var i = 0
        let end = count - 2
        while i < end {
            let tri = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8) | UInt32(bytes[i + 2])
            trigrams[tri, default: BitSet36()].set(slot)
            i += 1
        }
    }

    private mutating func removeTrigramsRange(_ bytes: [UInt8], endByte: Int, slot: Int) {
        let limit = min(bytes.count, endByte)
        guard limit >= 3 else { return }
        var i = 0
        let end = limit - 2
        while i < end {
            let tri = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8) | UInt32(bytes[i + 2])
            if trigrams[tri] != nil {
                trigrams[tri]!.clear(slot)
                if trigrams[tri]!.isEmpty { trigrams.removeValue(forKey: tri) }
            }
            i += 1
        }
    }

    @inline(__always)
    private static func packHead(_ word: [UInt8]) -> UInt32 {
        let len = UInt32(min(word.count, 255))
        let b1 = UInt32(word[1])
        let b2 = word.count >= 3 ? UInt32(word[2]) : 0
        return (b1 << 16) | (b2 << 8) | len
    }

    private mutating func addVocab(_ bytes: [UInt8], slot: Int) {
        let count = bytes.count
        var start = 0
        while start < count {
            guard Fuzzy.inWord(bytes[start]) else { start += 1; continue }
            var end = start + 1
            while end < count, Fuzzy.inWord(bytes[end]) { end += 1 }
            if end - start >= 2 {
                let word = Array(bytes[start..<end])
                if let loc = vocabLookup[word] {
                    vocabByFirstByte[loc.bucket].slots[loc.index].set(slot)
                } else {
                    let b = Int(word[0])
                    let idx = vocabByFirstByte[b].heads.count
                    var bits = BitSet36()
                    bits.set(slot)
                    vocabByFirstByte[b].heads.append(Self.packHead(word))
                    vocabByFirstByte[b].words.append(word)
                    vocabByFirstByte[b].slots.append(bits)
                    vocabLookup[word] = (b, idx)
                }
            }
            start = end
        }
    }

    private mutating func removeVocabRange(_ bytes: [UInt8], endByte: Int, slot: Int) {
        let limit = min(bytes.count, endByte)
        var start = 0
        while start < limit {
            guard Fuzzy.inWord(bytes[start]) else { start += 1; continue }
            var end = start + 1
            while end < limit, Fuzzy.inWord(bytes[end]) { end += 1 }
            if end - start >= 2 {
                let word = Array(bytes[start..<end])
                if let loc = vocabLookup[word] {
                    vocabByFirstByte[loc.bucket].slots[loc.index].clear(slot)
                    if vocabByFirstByte[loc.bucket].slots[loc.index].isEmpty {
                        vocabLookup.removeValue(forKey: word)
                        let lastIdx = vocabByFirstByte[loc.bucket].heads.count - 1
                        if loc.index != lastIdx {
                            let movedHead = vocabByFirstByte[loc.bucket].heads[lastIdx]
                            let movedWord = vocabByFirstByte[loc.bucket].words[lastIdx]
                            let movedSlots = vocabByFirstByte[loc.bucket].slots[lastIdx]
                            vocabByFirstByte[loc.bucket].heads[loc.index] = movedHead
                            vocabByFirstByte[loc.bucket].words[loc.index] = movedWord
                            vocabByFirstByte[loc.bucket].slots[loc.index] = movedSlots
                            vocabLookup[movedWord] = loc
                        }
                        vocabByFirstByte[loc.bucket].heads.removeLast()
                        vocabByFirstByte[loc.bucket].words.removeLast()
                        vocabByFirstByte[loc.bucket].slots.removeLast()
                    }
                }
            }
            start = end
        }
    }

    @discardableResult
    func narrowByTrigrams(_ word: UnsafeBufferPointer<UInt8>, into candidates: inout BitSet36, narrowed: inout Bool) -> Bool {
        let len = word.count
        guard len >= 3 else { return true }
        let last = len - 3
        let tri0 = (UInt32(word[0]) << 16) | (UInt32(word[1]) << 8) | UInt32(word[2])
        guard let b0 = trigrams[tri0] else {
            candidates = BitSet36()
            narrowed = true
            return false
        }
        if !narrowed {
            candidates = b0
            narrowed = true
        } else {
            candidates.formIntersection(b0)
            if candidates.isEmpty { return false }
        }
        if last > 0 {
            let triLast = (UInt32(word[last]) << 16) | (UInt32(word[last + 1]) << 8) | UInt32(word[last + 2])
            if triLast != tri0 {
                guard let bLast = trigrams[triLast] else {
                    candidates = BitSet36()
                    return false
                }
                candidates.formIntersection(bLast)
                if candidates.isEmpty { return false }
            }
            if last > 1 {
                let step = len <= 6 ? 1 : 2
                var i = step
                while i < last {
                    let tri = (UInt32(word[i]) << 16) | (UInt32(word[i + 1]) << 8) | UInt32(word[i + 2])
                    guard let found = trigrams[tri] else {
                        candidates = BitSet36()
                        return false
                    }
                    candidates.formIntersection(found)
                    if candidates.isEmpty { return false }
                    i += step
                }
            }
        }
        return true
    }

    func fuzzyCandidates(for word: UnsafeBufferPointer<UInt8>) -> BitSet36 {
        let allowed = Fuzzy.allowedDistance(for: word.count)
        guard allowed > 0 else { return BitSet36() }
        let minLen = UInt32(min(255, max(2, word.count - allowed)))
        let b0 = word[0]
        let b1 = word[1]
        var bits = BitSet36()

        let bucket0 = vocabByFirstByte[Int(b0)]
        let heads0 = bucket0.heads
        for idx in 0..<heads0.count {
            if (heads0[idx] & 0xFF) < minLen { continue }
            if Fuzzy.nearlyWord(word, bucket0.words[idx], allowed: allowed) {
                bits.formUnion(bucket0.slots[idx])
            }
        }

        if b1 != b0 {
            let bucket1 = vocabByFirstByte[Int(b1)]
            let heads1 = bucket1.heads
            let b0Shift = UInt32(b0) << 16
            if allowed == 1 {
                let t2 = word[2]
                let checkThird = b0 != t2
                let b2A = UInt32(t2) << 8
                let b2B = UInt32(b1) << 8
                for idx in 0..<heads1.count {
                    let h = heads1[idx]
                    if (h & 0xFF) < minLen || (h & 0x00FF_0000) != b0Shift { continue }
                    if checkThird {
                        let hb2 = h & 0x0000_FF00
                        if hb2 != b2A && hb2 != b2B { continue }
                    }
                    if Fuzzy.nearlyWord(word, bucket1.words[idx], allowed: 1) {
                        bits.formUnion(bucket1.slots[idx])
                    }
                }
            } else {
                for idx in 0..<heads1.count {
                    let h = heads1[idx]
                    if (h & 0xFF) < minLen || (h & 0x00FF_0000) != b0Shift { continue }
                    if Fuzzy.nearlyWord(word, bucket1.words[idx], allowed: allowed) {
                        bits.formUnion(bucket1.slots[idx])
                    }
                }
            }
        }
        return bits
    }
}

private struct LoadedHistory: Sendable {
    var visits: [String: Visit] = [:]
    var pageText: [String: PageText] = [:]
    var weights: [String: Double] = [:]
    var visitedHosts: Set<String> = []
    var cleaned = false
    var corrupt = false
}

// Quitting may need the result before the main queue gets its turn. The work
// still runs off that queue; only the final write waits for it.
private final class HistoryLoad: @unchecked Sendable {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var loaded = LoadedHistory()

    init() { group.enter() }

    func finish(_ result: LoadedHistory) {
        lock.lock()
        loaded = result
        lock.unlock()
        group.leave()
    }

    func result() -> LoadedHistory {
        group.wait()
        lock.lock()
        defer { lock.unlock() }
        return loaded
    }
}

@MainActor
final class History: ObservableObject {
    private var visits: [String: Visit] = [:] {
        didSet {
            if !suppressRecentNote { recentCache = nil }
            guard !publishingLoad else { return }
            objectWillChange.send()
            if !suppressRecentNote { noteRecent() }
        }
    }
    /// Sent when the last few places have changed, for the History menu,
    /// once a turn at most. The menu bar is drawn from the window's changes,
    /// and passing on every change to the history — a background tab's
    /// title counting its unread mail, say — drew every window and the menu
    /// bar again for a list that was the same.
    let recentChanges = PassthroughSubject<Void, Never>()
    /// What the menu was last drawn from: which places, in order, and whether
    /// each had a title yet (an untitled one shows its address). Not the
    /// title itself: one that keeps ticking is the same list for the menu.
    private struct Shown: Equatable {
        let key: String
        let titled: Bool
    }
    private var recentShown: [Shown]?
    private var recentQueued = false
    private func noteRecent() {
        guard !recentQueued else { return }
        recentQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            recentQueued = false
            let now = recent().map { Shown(key: $0.key, titled: !$0.title.isEmpty) }
            guard now != recentShown else { return }
            recentShown = now
            recentChanges.send()
        }
    }
    /// The last few places, as the History menu lists them. The menu bar is
    /// drawn again whenever anything in the window changes — every key typed
    /// into the address field included — and sorting the whole history for
    /// it each time cost more than everything else a key press does.
    private var recentCache: [Trace]?
    /// Something in memory the file doesn't have yet.
    private var owed = false
    /// A write waiting out `save`'s pause.
    private var pausing = false
    /// Visits counted at most: far more than anyone makes, and room to add.
    static let mostVisits = 1_000_000_000
    /// Places kept: in the file, and in memory once a session has run long
    /// enough to be cut (see `prune`).
    nonisolated static let cap = 2_000
    /// How far memory may run past `cap` before it is cut back to it, so a
    /// busy day's browsing sorts the history once every few hundred pages
    /// and not once for each. Also how many of the newest places the cut
    /// keeps whatever they score.
    static let slack = 250
    /// These are derived once when a visit enters memory. Suggestions run on
    /// every keystroke, so neither URL parsing nor address formatting belongs
    /// in that loop.
    private var pageText: [String: PageText] = [:]
    /// Frecency under each address prefix, as of `epoch`, faded on reading.
    private var weights: [String: Double] = [:]
    private let epoch = Date()
    /// Frecency's month, in seconds.
    nonisolated private static let fading = 30.0 * 86_400
    /// A name the app merely knows: under one fresh visit.
    nonisolated private static let knownWeight = log(1.5)
    private var visitedHosts: Set<String> = []
    private var hostCounts: [String: Int] = [:]
    private var hostVisitTotals: [String: Int] = [:]
    private var searchIndex = HistorySearchIndex()
    private var dirtyTitleKeys: Set<String> = []
    private var suppressRecentNote = false

    nonisolated private static let log2Value = log(2.0)

    private let fileName: String
    /// Its profile deleted: nothing more is written.
    private var retired = false
    private var loading: HistoryLoad?
    private var duringLoad: [(History) -> Void] = []
    private var publishingLoad = false

    init(file: String = "history.json", read: @escaping @Sendable (URL) -> Data? = { try? Data(contentsOf: $0) }) {
        fileName = file
        load(read: read)
    }

    func retire() {
        retired = true
        visits = [:]
        pageText = [:]
        weights = [:]
        visitedHosts = []
        hostCounts = [:]
        hostVisitTotals = [:]
        dirtyTitleKeys.removeAll()
        searchIndex.clear()
        Disk.remove(file)
    }

    /// URL identity ignores fragments and a path's trailing slashes, as
    /// popularity does (`trail`), normalizes the scheme and host, and keeps
    /// the rest of the path and the query as spelled.
    nonisolated private static func cleanWebAuthorityEnd(in raw: String) -> (schemeLen: Int, authEnd: String.UTF8View.Index, hasPort: Bool)? {
        let utf8 = raw.utf8
        let count = utf8.count
        let schemeLen: Int
        if raw.hasPrefix("https://") {
            schemeLen = 8
        } else if raw.hasPrefix("http://") {
            schemeLen = 7
        } else {
            return nil
        }
        guard count > schemeLen else { return nil }
        var idx = utf8.index(utf8.startIndex, offsetBy: schemeLen)
        var hostLen = 0
        var inPort = false
        var portLen = 0
        var portVal = 0
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b == 0x2F || b == 0x3F || b == 0x23 { break }
            if !inPort {
                if b == 0x3A {
                    guard hostLen > 0 else { return nil }
                    inPort = true
                } else if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2E || b == 0x2D {
                    hostLen += 1
                } else {
                    return nil
                }
            } else {
                guard b >= 0x30 && b <= 0x39 else { return nil }
                if portLen == 0 && b == 0x30 { return nil }
                portLen += 1
                if portLen > 5 { return nil }
                portVal = portVal * 10 + Int(b - 0x30)
                if portVal > 65535 { return nil }
            }
            idx = utf8.index(after: idx)
        }
        guard hostLen > 0, !inPort || portLen > 0 else { return nil }
        return (schemeLen, idx, inPort)
    }

    nonisolated static func identity(for url: URL) -> String {
        if url.baseURL == nil {
            let raw = url.absoluteString
            if let info = cleanWebAuthorityEnd(in: raw) {
                let utf8 = raw.utf8
                var cleanTail = true
                var hashIdx: String.UTF8View.Index?
                var scan = info.authEnd
                while scan < utf8.endIndex {
                    let b = utf8[scan]
                    if b < 0x21 || b > 0x7E || b == 0x5B || b == 0x5D {
                        cleanTail = false
                        break
                    }
                    if b == 0x23 {
                        hashIdx = scan
                        break
                    }
                    scan = utf8.index(after: scan)
                }
                if cleanTail {
                    if info.authEnd == utf8.endIndex {
                        return raw + "/"
                    }
                    let sep = utf8[info.authEnd]
                    if sep == 0x2F {
                        if let h = hashIdx { return String(raw[..<h]) }
                        return raw
                    }
                    if sep == 0x23 {
                        return String(raw[..<info.authEnd]) + "/"
                    }
                    if sep == 0x3F {
                        let tailEnd = hashIdx ?? utf8.endIndex
                        return String(raw[..<info.authEnd]) + "/" + String(raw[info.authEnd..<tailEnd])
                    }
                }
            }
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = parts.host?.lowercased()
        parts.user = nil
        parts.password = nil
        parts.fragment = nil
        // x.com and x.com/, team/api and team/api/: one page each.
        while parts.percentEncodedPath.hasSuffix("/") { parts.percentEncodedPath.removeLast() }
        return parts.string ?? url.absoluteString
    }

    nonisolated static func kept(_ url: URL) -> URL? {
        if url.baseURL == nil, cleanWebAuthorityEnd(in: url.absoluteString) != nil {
            return url
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        guard parts.user != nil || parts.password != nil else { return url }
        parts.user = nil
        parts.password = nil
        return parts.url
    }

    private static func isWeb(_ url: URL) -> Bool {
        guard let scheme = url.scheme else { return false }
        return scheme == "https" || scheme == "http" || scheme.lowercased() == "https" || scheme.lowercased() == "http"
    }

    nonisolated private static func isHomepage(_ url: URL) -> Bool {
        let path = url.path()
        return path.isEmpty || path == "/"
    }

    nonisolated private static func hostEndByte(in searchable: String) -> Int {
        var copy = searchable
        return copy.withUTF8 { bytes in
            for i in 0..<bytes.count {
                let b = bytes[i]
                if b == 0x2F || b == 0x3F || b == 0x23 { return i }
            }
            return bytes.count
        }
    }

    nonisolated private static func pageText(for url: URL, title: String = "") -> PageText {
        var shownURL = url
        if url.baseURL != nil || url.absoluteString.utf8.contains(0x23) {
            if var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                parts.fragment = nil
                shownURL = parts.url ?? url
            }
        }
        let address = Address.editable(shownURL)
        let searchable = stripped(address)
        let host = (shownURL.host()?.lowercased() ?? "")
        let bareHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        let path = shownURL.path()
        let titleLower = title.lowercased()
        return PageText(
            address: address,
            searchable: searchable,
            host: bareHost,
            homepage: path.isEmpty || path == "/",
            findable: titleLower + " " + searchable,
            trail: trail(of: searchable),
            hostEndByte: hostEndByte(in: searchable),
            titleByteCount: titleLower.utf8.count
        )
    }

    nonisolated private static func trail(of searchable: String) -> [String] {
        let own = searchable.hasSuffix("/") ? String(searchable.dropLast()) : searchable
        let path = own.prefix { $0 != "?" && $0 != "#" }
        var trail = path.indices.filter { path[$0] == "/" }.map { String(path[..<$0]) }
        if path.endIndex < own.endIndex { trail.append(String(path)) }
        return trail + [own]
    }

    nonisolated static func stripped(_ address: String) -> String {
        let utf8 = address.utf8
        if let first = utf8.first, let last = utf8.last,
           first != 0x20 && first != 0x09 && last != 0x20 && last != 0x09 {
            var cleanASCII = true
            for b in utf8 {
                if b >= 0x80 || (b >= 0x41 && b <= 0x5A) { cleanASCII = false; break }
            }
            if cleanASCII {
                if !address.hasPrefix("https://") && !address.hasPrefix("http://") && !address.hasPrefix("www.") {
                    return address
                }
                var text = address
                if text.hasPrefix("https://") {
                    text = String(text.dropFirst(8))
                } else if text.hasPrefix("http://") {
                    text = String(text.dropFirst(7))
                }
                if text.hasPrefix("www.") { text = String(text.dropFirst(4)) }
                return text
            }
        }
        var text = address.trimmingCharacters(in: .whitespaces).lowercased()
        if text.hasPrefix("https://") {
            text = String(text.dropFirst(8))
        } else if text.hasPrefix("http://") {
            text = String(text.dropFirst(7))
        }
        if text.hasPrefix("www.") { text = String(text.dropFirst(4)) }
        return text
    }

    private func flushDirtyTitles() {
        guard !dirtyTitleKeys.isEmpty else { return }
        for key in dirtyTitleKeys {
            guard let visit = visits[key], let text = pageText[key] else { continue }
            searchIndex.retitle(key: key, title: visit.title, findable: text.findable, titleByteCount: text.titleByteCount)
        }
        dirtyTitleKeys.removeAll(keepingCapacity: true)
    }

    private func remember(_ visit: Visit, url: URL? = nil) {
        dirtyTitleKeys.remove(visit.key)
        if var existing = pageText[visit.key] {
            let newWeight = weight(of: visit)
            let deltaWeight = newWeight - existing.weight
            if deltaWeight != 0 {
                credit(existing, by: deltaWeight)
                existing.weight = newWeight
            }
            let deltaCount = visit.count - existing.visitCount
            if deltaCount != 0 {
                if !existing.host.isEmpty {
                    hostVisitTotals[existing.host, default: 0] += deltaCount
                }
                existing.visitCount = visit.count
            }
            let titleLower = visit.title.lowercased()
            let newTitleBytes = titleLower.utf8.count
            let newFindable = titleLower + " " + existing.searchable
            if existing.findable != newFindable {
                existing.findable = newFindable
                existing.titleByteCount = newTitleBytes
            }
            pageText[visit.key] = existing
            let last = existing.trail.last ?? ""
            searchIndex.upsert(visit: visit, text: existing, trailWeight: weights[last] ?? 0)
            return
        }
        guard let page = url ?? URL(string: visit.url) else { return }
        var text = History.pageText(for: page, title: visit.title)
        text.weight = weight(of: visit)
        text.visitCount = visit.count
        credit(text, by: text.weight)
        pageText[visit.key] = text
        if !text.host.isEmpty {
            hostCounts[text.host, default: 0] += 1
            hostVisitTotals[text.host, default: 0] += visit.count
            visitedHosts.insert(text.host)
        }
        let last = text.trail.last ?? ""
        searchIndex.upsert(visit: visit, text: text, trailWeight: weights[last] ?? 0)
    }

    private func weight(of visit: Visit) -> Double {
        Double(visit.count) * exp(visit.last.timeIntervalSince(epoch) / History.fading)
    }

    private func credit(_ text: PageText, by weight: Double) {
        for prefix in text.trail {
            let had = weights[prefix] ?? 0
            let now = had + weight
            if now > had * 1e-9 {
                weights[prefix] = now
                searchIndex.setTrailWeight(prefix, weight: now)
            } else {
                weights[prefix] = nil
                searchIndex.setTrailWeight(prefix, weight: 0)
            }
        }
    }

    private func forgetText(for key: String) {
        dirtyTitleKeys.remove(key)
        if let old = pageText.removeValue(forKey: key) {
            credit(old, by: -old.weight)
            if !old.host.isEmpty {
                let left = (hostCounts[old.host] ?? 1) - 1
                if left <= 0 {
                    hostCounts.removeValue(forKey: old.host)
                    visitedHosts.remove(old.host)
                } else {
                    hostCounts[old.host] = left
                }
                let remVisits = (hostVisitTotals[old.host] ?? 0) - old.visitCount
                if remVisits <= 0 {
                    hostVisitTotals.removeValue(forKey: old.host)
                } else {
                    hostVisitTotals[old.host] = remVisits
                }
            }
        }
        searchIndex.remove(key: key)
    }

    nonisolated private static func homepage(of url: URL) -> URL? {
        if url.baseURL == nil {
            let raw = url.absoluteString
            if let info = cleanWebAuthorityEnd(in: raw) {
                let homeString = String(raw[..<info.authEnd]) + "/"
                if homeString == raw { return url }
                return URL(string: homeString)
            }
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.user = nil
        parts.password = nil
        parts.percentEncodedPath = "/"
        parts.percentEncodedQuery = nil
        parts.fragment = nil
        return parts.url
    }

    func record(_ url: URL, title: String, at now: Date = Date()) {
        if loading != nil { duringLoad.append { $0.record(url, title: title, at: now) } }
        guard History.isWeb(url), let url = History.kept(url) else { return }
        let key = History.identity(for: url)
        guard !key.isEmpty else { return }

        if !History.isHomepage(url), let homeURL = History.homepage(of: url) {
            let root = History.identity(for: homeURL)
            var home = visits[root] ?? Visit(
                url: homeURL.absoluteString, key: root, title: "", count: 0, last: now
            )
            home.count = min(History.mostVisits, home.count + 1)
            home.last = now
            visits[root] = home
            remember(home, url: homeURL)
        }

        let updated: Visit
        if var seen = visits[key] {
            seen.count = min(History.mostVisits, seen.count + 1)
            seen.last = now
            seen.url = url.absoluteString
            if !title.isEmpty { seen.title = title }
            visits[key] = seen
            updated = seen
        } else {
            let created = Visit(
                url: url.absoluteString,
                key: key,
                title: title,
                count: 1,
                last: now
            )
            visits[key] = created
            updated = created
        }
        remember(updated, url: url)
        prune()
        save()
    }

    private func prune() {
        guard visits.count > History.cap + History.slack else { return }
        let now = Date()
        let newest = visits.values.sorted { $0.last > $1.last }.prefix(History.slack)
        var kept = Set(newest.map(\.key))
        let best = History.ranked(visits.values.filter { !kept.contains($0.key) }, now: now)
            .prefix(History.cap - History.slack)
        kept.formUnion(best.map(\.key))
        let dropped = Set(visits.keys).subtracting(kept)
        visits = visits.filter { kept.contains($0.key) }
        for key in dropped {
            forgetText(for: key)
        }
        if searchIndex.overflow && visits.count <= BitSet36.capacity {
            dirtyTitleKeys.removeAll(keepingCapacity: true)
            searchIndex.rebuild(visits: visits, pageText: pageText, weights: weights)
        }
    }

    /// Somewhere another browser has been. Counted as it was counted there,
    /// so a site visited daily for a year outranks one seen once — the day
    /// you switch, the field already knows you.
    func take(_ url: URL, title: String, count: Int, last: Date) {
        if loading != nil { duringLoad.append { $0.take(url, title: title, count: count, last: last) } }
        guard History.isWeb(url), let url = History.kept(url) else { return }
        let key = History.identity(for: url)
        guard !key.isEmpty else { return }
        if var seen = visits[key] {
            // The larger of the two, not their sum: the same browser brought
            // in again must not count every visit twice.
            seen.count = min(History.mostVisits, max(seen.count, count))
            if last > seen.last { seen.last = last }
            if seen.title.isEmpty { seen.title = title }
            visits[key] = seen
            remember(seen, url: url)
        } else {
            let visit = Visit(url: url.absoluteString, key: key, title: title, count: min(max(count, 0), History.mostVisits), last: last)
            visits[key] = visit
            remember(visit, url: url)
        }
        prune()
    }

    /// After a batch of `take`s.
    func settle() { save() }

    /// `run` once this history is read from its file: now, if it is.
    private func whenLoaded(_ run: @escaping (History) -> Void) {
        if loading != nil { duringLoad.append(run) } else { run(self) }
    }

    /// Every visit `other` keeps, taken in as an import takes them, once
    /// both are read (see Spaces.seedHistories).
    func takeAll(from other: History) {
        other.whenLoaded { source in
            let visits = Array(source.visits.values)
            self.whenLoaded { history in
                for visit in visits {
                    guard let url = URL(string: visit.url) else { continue }
                    history.take(url, title: visit.title, count: visit.count, last: visit.last)
                }
                history.settle()
            }
        }
    }

    func retitle(_ url: URL, _ title: String) {
        if loading != nil { duringLoad.append { $0.retitle(url, title) } }
        let key = History.identity(for: url)
        guard !title.isEmpty, var seen = visits[key], seen.title != title else { return }
        let first = seen.title.isEmpty
        let joins = first && pageText[key]?.homepage == true
        seen.title = title
        let cached = joins ? nil : recentCache
        if let cached {
            if let idx = cached.firstIndex(where: { $0.key == key }) {
                var next = cached
                let trace = next[idx]
                next[idx] = Trace(key: key, address: trace.address, title: title, url: trace.url, last: trace.last, count: trace.count)
                let skipNote = !first
                suppressRecentNote = skipNote
                visits[key] = seen
                suppressRecentNote = false
                recentCache = next
            } else {
                suppressRecentNote = true
                visits[key] = seen
                suppressRecentNote = false
            }
        } else {
            visits[key] = seen
        }
        if var old = pageText[key] {
            let titleLower = title.lowercased()
            let newFindable = titleLower + " " + old.searchable
            old.findable = newFindable
            old.titleByteCount = titleLower.utf8.count
            pageText[key] = old
            dirtyTitleKeys.insert(key)
        } else {
            remember(seen, url: url)
        }
        if first { save() } else { owed = true }
    }

    /// How far back Clear History reaches: Safari's choices (#1835), then Brave's, and a custom start.
    enum Span: String, CaseIterable, Identifiable {
        case lastHour
        case today
        case todayAndYesterday
        case lastDay
        case lastWeek
        case lastMonth
        case all
        case custom

        var id: String { rawValue }

        var title: String {
            switch self {
            case .lastHour: return "The last hour"
            case .today: return "Today"
            case .todayAndYesterday: return "Today and yesterday"
            case .lastDay: return "Last 24 hours"
            case .lastWeek: return "Last 7 days"
            case .lastMonth: return "Last 30 days"
            case .all: return "All history"
            case .custom: return "Custom…"
            }
        }

        /// The earliest moment cleared, or nil for all history or an unset custom date.
        func cutoff(now: Date = Date(), calendar: Calendar = .current, custom: Date? = nil) -> Date? {
            switch self {
            case .lastHour:
                return now.addingTimeInterval(-3600)
            case .today:
                return calendar.startOfDay(for: now)
            case .todayAndYesterday:
                let startOfToday = calendar.startOfDay(for: now)
                return calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday.addingTimeInterval(-86_400)
            case .lastDay:
                return now.addingTimeInterval(-86_400)
            case .lastWeek:
                return calendar.date(byAdding: .day, value: -7, to: now) ?? now.addingTimeInterval(-7 * 86_400)
            case .lastMonth:
                return calendar.date(byAdding: .day, value: -30, to: now) ?? now.addingTimeInterval(-30 * 86_400)
            case .all:
                return nil
            case .custom:
                return custom
            }
        }
    }

    func forget() {
        if loading != nil { duringLoad.append { $0.forget() } }
        visits = [:]
        pageText = [:]
        weights = [:]
        visitedHosts = []
        hostCounts = [:]
        hostVisitTotals = [:]
        dirtyTitleKeys.removeAll()
        searchIndex.clear()
        save()
    }

    func forget(since cutoff: Date?) {
        guard let cutoff else {
            forget()
            return
        }
        if loading != nil { duringLoad.append { $0.forget(since: cutoff) } }
        removeVisits(visits.values.filter { $0.last >= cutoff })
    }

    /// A selection and a time range both remove a batch. Keep a single
    /// removal cheap, and publish once after all the indexes agree.
    /// `iconless` are hidden homes taken along: a site's "/" icon also
    /// stands for the whole site (imported, or kept from before pages),
    /// and bookmarks wear it, so it stays.
    private func removeVisits(_ doomed: [Visit], iconless: Set<String> = []) {
        guard !doomed.isEmpty else { return }
        if doomed.count == 1 {
            let visit = doomed[0]
            if !iconless.contains(visit.key), let url = URL(string: visit.url) { Favicons.shared.forget(url) }
            forgetText(for: visit.key)
            visits[visit.key] = nil
            save()
            return
        }
        for visit in doomed {
            if !iconless.contains(visit.key), let url = URL(string: visit.url) { Favicons.shared.forget(url) }
            forgetText(for: visit.key)
        }
        let removed = Set(doomed.map(\.key))
        visits = visits.filter { !removed.contains($0.key) }
        save()
    }

    /// Everywhere you have been, newest first, for the window that shows it.
    struct Trace: Identifiable, Equatable {
        let key: String
        /// A reversible address for display; `key` is the stable URL identity.
        let address: String
        let title: String
        let url: URL
        let last: Date
        let count: Int

        var id: String { key }
    }

    func everything(matching typed: String = "") -> [Trace] {
        let needle = typed.trimmingCharacters(in: .whitespaces).lowercased()
        let needleBytes = needle.isEmpty ? [] : Array(needle.utf8)
        if !needleBytes.isEmpty { flushDirtyTitles() }
        var matched: [(visit: Visit, address: String)] = []
        matched.reserveCapacity(needle.isEmpty ? visits.count : 64)
        for visit in visits.values {
            let text = pageText[visit.key]
            if visit.title.isEmpty && text?.homepage == true { continue }
            if !needleBytes.isEmpty {
                let hit: Bool
                if let slotID = searchIndex.slotByKey[visit.key] {
                    let slot = searchIndex.slots[slotID]
                    hit = slot.searchableUTF8.withUnsafeBufferPointer { Fuzzy.contains($0, needleBytes) }
                        || slot.findableUTF8.withUnsafeBufferPointer { buf in
                            let titleLen = min(slot.titleByteCount, buf.count)
                            return Fuzzy.contains(UnsafeBufferPointer(rebasing: buf[..<titleLen]), needleBytes)
                        }
                } else if let text {
                    var searchable = text.searchable
                    var findable = text.findable
                    hit = searchable.withUTF8 { Fuzzy.contains($0, needleBytes) }
                        || findable.withUTF8 { buf in
                            let titleLen = min(text.titleByteCount, buf.count)
                            return Fuzzy.contains(UnsafeBufferPointer(rebasing: buf[..<titleLen]), needleBytes)
                        }
                } else {
                    hit = visit.title.lowercased().contains(needle)
                }
                if !hit { continue }
            }
            matched.append((visit, text?.address ?? visit.key))
        }
        matched.sort { $0.visit.last > $1.visit.last }
        return matched.compactMap { entry in
            URL(string: entry.visit.url).map {
                Trace(
                    key: entry.visit.key,
                    address: entry.address,
                    title: entry.visit.title,
                    url: $0,
                    last: entry.visit.last,
                    count: entry.visit.count
                )
            }
        }
    }

    /// The page `everything()` lists at exactly this address, found by its
    /// key rather than by listing every page.
    func trace(at address: String) -> Trace? {
        guard let url = URL(string: address), let visit = visits[History.identity(for: url)],
              !(visit.title.isEmpty && pageText[visit.key]?.homepage == true),
              let kept = URL(string: visit.url), kept.absoluteString == address
        else { return nil }
        return Trace(key: visit.key, address: pageText[visit.key]?.address ?? visit.key, title: visit.title,
                     url: kept, last: visit.last, count: visit.count)
    }

    func forget(_ key: String) {
        forget(keys: [key])
    }

    /// The page at `address`, however it is spelled and whether or not the
    /// list shows it: a front door with no title is offered in the field all
    /// the same. By its key, so one still being read from the file goes too.
    func forget(at address: String) {
        guard let url = URL(string: address) else { return }
        forget(keys: [History.identity(for: url)])
    }

    /// Every visit from `start` to `end`, both included, in one batch: the
    /// front doors the list leaves out too, as `forget(since:)` takes them,
    /// but with the icon a bookmark may wear left.
    func forget(from start: Date, to end: Date) {
        if loading != nil { duringLoad.append { $0.forget(from: start, to: end) } }
        let doomed = visits.values.filter { $0.last >= start && $0.last <= end }
        let keys = Set(doomed.map(\.key))
        // As in forget(keys:): not told from half a history.
        let homes = loading == nil ? unreferencedHomes(removing: keys).subtracting(keys) : []
        let hidden = doomed.filter { $0.title.isEmpty && pageText[$0.key]?.homepage == true }.map(\.key)
        removeVisits(doomed + homes.compactMap { visits[$0] }, iconless: homes.union(hidden))
    }

    /// A deep page also gave its home a visit that the History list hides.
    /// Remove that credit with the last page that could have earned it.
    /// A named home is a visit of its own. Use the full home key here:
    /// the host shown in the field folds www, schemes and ports together.
    private func unreferencedHomes(removing keys: Set<String>) -> Set<String> {
        func homeKey(_ key: String) -> String? {
            guard let url = URL(string: key), let home = History.homepage(of: url) else { return nil }
            return History.identity(for: home)
        }

        var candidates = Set<String>()
        var hosts = Set<String>()
        for key in keys {
            guard let text = pageText[key], !text.homepage, let home = homeKey(key),
                  visits[home]?.title.isEmpty == true else { continue }
            candidates.insert(home)
            hosts.insert(text.host)
        }
        guard !candidates.isEmpty else { return [] }
        for (key, text) in pageText where !text.homepage && hosts.contains(text.host) && !keys.contains(key) {
            if let home = homeKey(key) { candidates.remove(home) }
            if candidates.isEmpty { break }
        }
        return candidates
    }

    func forget(keys selected: Set<String>) {
        // Replay the original selection against the full history. A page
        // still on disk might be keeping the same home in the field.
        let homes = loading == nil ? unreferencedHomes(removing: selected).subtracting(selected) : []
        let keys = selected.union(homes)
        if keys.isEmpty { return }
        if loading != nil { duringLoad.append { $0.forget(keys: keys) } }
        removeVisits(keys.compactMap { visits[$0] }, iconless: homes)
    }

    /// The last eight places, newest first; worked out again only once the
    /// history has changed.
    func recent() -> [Trace] {
        if let recentCache { return recentCache }
        // One pass keeping the newest eight, as `everything()` would list
        // them, rather than sorting the whole history and making a Trace of
        // every visit for the first eight of them.
        var newest: [(visit: Visit, url: URL)] = []
        for visit in visits.values where !(visit.title.isEmpty && pageText[visit.key]?.homepage == true) {
            if newest.count == 8, let last = newest.last, visit.last <= last.visit.last { continue }
            guard let url = URL(string: visit.url) else { continue }
            let at = newest.firstIndex { visit.last > $0.visit.last } ?? newest.count
            newest.insert((visit, url), at: at)
            if newest.count > 8 { newest.removeLast() }
        }
        let made = newest.map { visit, url in
            Trace(key: visit.key, address: pageText[visit.key]?.address ?? visit.key, title: visit.title,
                  url: url, last: visit.last, count: visit.count)
        }
        recentCache = made
        return made
    }

    // MARK: - reading

    nonisolated private static func splitWordRanges(_ bytes: UnsafeBufferPointer<UInt8>, needle: String) -> [Range<Int>] {
        let count = bytes.count
        var hasNonASCII = false
        for i in 0..<count where bytes[i] >= 0x80 {
            hasNonASCII = true
            break
        }
        var ranges: [Range<Int>] = []
        ranges.reserveCapacity(4)
        if !hasNonASCII {
            var i = 0
            while i < count {
                while i < count {
                    let b = bytes[i]
                    if b == 0x20 || (b >= 0x09 && b <= 0x0D) { i += 1 } else { break }
                }
                let start = i
                while i < count {
                    let b = bytes[i]
                    if b == 0x20 || (b >= 0x09 && b <= 0x0D) { break }
                    i += 1
                }
                if i > start { ranges.append(start..<i) }
            }
            return ranges
        }
        let utf8 = needle.utf8
        for sub in needle.split(whereSeparator: \.isWhitespace) {
            let lo = utf8.distance(from: utf8.startIndex, to: sub.startIndex)
            let hi = utf8.distance(from: utf8.startIndex, to: sub.endIndex)
            if hi > lo { ranges.append(lo..<hi) }
        }
        return ranges
    }

    func suggestions(for typed: String, limit: Int = 5) -> [Suggestion] {
        guard limit > 0 else { return [] }
        let needle = strip(typed)
        guard !needle.isEmpty else { return [] }
        flushDirtyTitles()

        var needleCopy = needle
        return needleCopy.withUTF8 { bytes in
            let wordRanges = History.splitWordRanges(bytes, needle: needle)
            guard !wordRanges.isEmpty else { return [] }
            let fade = exp(-Date().timeIntervalSince(epoch) / History.fading)
            let invFade = 1.0 / fade
            var best: [(Suggestion, Double, Int)] = []
            best.reserveCapacity(limit)
            var minScore = -Double.infinity
            var minKeyBytes = 0
            var cutoffW4 = -1.0
            var cutoffW2 = -1.0
            var cutoffW1 = -1.0
            var lastW = -1.0
            var lastLP = History.log2Value

            @inline(__always)
            func logPop(_ w: Double) -> Double {
                if w <= 0 { return History.log2Value }
                if w == lastW { return lastLP }
                let lp = log(2.0 + w * fade)
                lastW = w
                lastLP = lp
                return lp
            }

            @inline(__always)
            func updateCutoffs() {
                guard best.count == limit else { return }
                let last = best[limit - 1]
                minScore = last.1
                minKeyBytes = last.2
                let r4 = exp(minScore * 0.25) - 2.0
                cutoffW4 = r4 > 0 ? (r4 * invFade) * (1.0 - 1e-9) - 1e-12 : -1.0
                let r2 = exp(minScore * 0.5) - 2.0
                cutoffW2 = r2 > 0 ? (r2 * invFade) * (1.0 - 1e-9) - 1e-12 : -1.0
                let r1 = exp(minScore) - 2.0
                cutoffW1 = r1 > 0 ? (r1 * invFade) * (1.0 - 1e-9) - 1e-12 : -1.0
            }

            @inline(__always)
            func ahead(_ score: Double, _ keyBytes: Int, of other: (Suggestion, Double, Int)) -> Bool {
                score == other.1 ? keyBytes < other.2 : score > other.1
            }

            @inline(__always)
            func beatsMin(_ score: Double, _ keyBytes: Int) -> Bool {
                score == minScore ? keyBytes < minKeyBytes : score > minScore
            }

            func offer(_ keyBytes: Int, _ score: Double, _ make: () -> Suggestion?) {
                if best.count == limit, !beatsMin(score, keyBytes) { return }
                guard let made = make() else { return }
                let idx = best.firstIndex { ahead(score, keyBytes, of: $0) } ?? best.endIndex
                best.insert((made, score, keyBytes), at: idx)
                if best.count > limit { best.removeLast() }
                updateCutoffs()
            }

            @inline(__always)
            func visitedSlot(_ slot: HistorySearchIndex.Slot, _ fit: Double, _ lp: Double) {
                offer(slot.addressByteCount, fit * lp) {
                    URL(string: slot.urlString).map { Suggestion(key: slot.address, title: slot.title, url: $0, kind: .visited) }
                }
            }

            func known(_ site: KnownEntry, _ fit: Double) {
                offer(site.hostByteCount, fit * History.knownWeight) {
                    URL(string: "https://" + site.host).map { Suggestion(key: site.host, title: site.title, url: $0, kind: .known) }
                }
            }

            let shortQuery = bytes.count < 3
            var exactMatched = BitSet36()
            if !searchIndex.overflow {
                if shortQuery {
                    let candidates = Fuzzy.inWord(bytes[0]) ? searchIndex.hostStartBits[Int(bytes[0])] : searchIndex.allLive
                    candidates.forEachBitDescending { id in
                        let slot = searchIndex.slots[id]
                        if best.count == limit {
                            let w = slot.trailWeight
                            if w < cutoffW4 { return }
                            let lp = logPop(w)
                            if !beatsMin(4.0 * lp, slot.addressByteCount) { return }
                            guard let fit = History.fitShortBuf(bytes, searchable: slot.searchableUTF8, hostEndByte: slot.hostEndByte) else { return }
                            visitedSlot(slot, fit, lp)
                        } else {
                            guard let fit = History.fitShortBuf(bytes, searchable: slot.searchableUTF8, hostEndByte: slot.hostEndByte) else { return }
                            visitedSlot(slot, fit, logPop(slot.trailWeight))
                        }
                    }
                } else {
                    var candidates = searchIndex.allLive
                    var narrowed = false
                    for r in wordRanges where r.count >= 3 {
                        let w = UnsafeBufferPointer(rebasing: bytes[r])
                        if !searchIndex.narrowByTrigrams(w, into: &candidates, narrowed: &narrowed) { break }
                    }
                    if !candidates.isEmpty {
                        let hostCandidates: BitSet36
                        let nonHostCandidates: BitSet36
                        if Fuzzy.inWord(bytes[0]) {
                            var hc = candidates
                            hc.formIntersection(searchIndex.hostStartBits[Int(bytes[0])])
                            var nhc = candidates
                            nhc.subtract(hc)
                            hostCandidates = hc
                            nonHostCandidates = nhc
                        } else {
                            hostCandidates = candidates
                            nonHostCandidates = BitSet36()
                        }

                        if !hostCandidates.isEmpty {
                            hostCandidates.forEachBitDescending { id in
                                let slot = searchIndex.slots[id]
                                if best.count == limit {
                                    let w = slot.trailWeight
                                    if w < cutoffW4 { return }
                                    let lp = logPop(w)
                                    if !beatsMin(4.0 * lp, slot.addressByteCount) { return }
                                    guard History.holdsRanges(bytes, wordRanges, slot.findableUTF8) else { return }
                                    guard let fit = History.fitRanges(bytes, wordRanges, searchable: slot.searchableUTF8, hostEndByte: slot.hostEndByte, findable: slot.findableUTF8) else { return }
                                    visitedSlot(slot, fit, lp)
                                } else {
                                    guard History.holdsRanges(bytes, wordRanges, slot.findableUTF8) else { return }
                                    exactMatched.set(id)
                                    guard let fit = History.fitRanges(bytes, wordRanges, searchable: slot.searchableUTF8, hostEndByte: slot.hostEndByte, findable: slot.findableUTF8) else { return }
                                    visitedSlot(slot, fit, logPop(slot.trailWeight))
                                }
                            }
                        }

                        if !nonHostCandidates.isEmpty {
                            nonHostCandidates.forEachBitDescending { id in
                                let slot = searchIndex.slots[id]
                                if best.count == limit {
                                    let w = slot.trailWeight
                                    if w < cutoffW2 { return }
                                    let lp = logPop(w)
                                    if !beatsMin(2.0 * lp, slot.addressByteCount) { return }
                                    guard History.holdsRanges(bytes, wordRanges, slot.findableUTF8) else { return }
                                    let fit = History.fitFindableRanges(bytes, wordRanges, findable: slot.findableUTF8)
                                    visitedSlot(slot, fit, lp)
                                } else {
                                    guard History.holdsRanges(bytes, wordRanges, slot.findableUTF8) else { return }
                                    exactMatched.set(id)
                                    let fit = History.fitFindableRanges(bytes, wordRanges, findable: slot.findableUTF8)
                                    visitedSlot(slot, fit, logPop(slot.trailWeight))
                                }
                            }
                        }
                    }
                }
            } else {
                for slot in searchIndex.slots where slot.alive {
                    if best.count == limit && slot.trailWeight < cutoffW4 { continue }
                    guard History.holdsRanges(bytes, wordRanges, slot.findableUTF8),
                          let fit = History.fitRanges(bytes, wordRanges, searchable: slot.searchableUTF8, hostEndByte: slot.hostEndByte, findable: slot.findableUTF8)
                    else { continue }
                    visitedSlot(slot, fit, logPop(slot.trailWeight))
                }
            }

            if best.count < limit || minScore <= 4.0 * History.knownWeight {
                let kIdx = History.knownIndex
                var mask: UInt64
                if shortQuery {
                    mask = Fuzzy.inWord(bytes[0]) ? kIdx.hostStartMask[Int(bytes[0])] : kIdx.allMask
                } else {
                    mask = kIdx.allMask
                    for r in wordRanges where r.count >= 3 {
                        let w = UnsafeBufferPointer(rebasing: bytes[r])
                        mask &= kIdx.trigramMask(for: w)
                        if mask == 0 { break }
                    }
                }
                while mask != 0 {
                    let bit = mask.trailingZeroBitCount
                    mask &= mask &- 1
                    let site = History.knownText[bit]
                    if visitedHosts.contains(site.host) { continue }
                    if shortQuery {
                        guard let fit = History.fitShortBuf(bytes, searchable: site.hostUTF8, hostEndByte: site.hostUTF8.count) else { continue }
                        known(site, fit)
                    } else {
                        guard History.holdsRanges(bytes, wordRanges, site.findableUTF8),
                              let fit = History.fitRanges(bytes, wordRanges, searchable: site.hostUTF8, hostEndByte: site.hostUTF8.count, findable: site.findableUTF8)
                        else { continue }
                        known(site, fit)
                    }
                }
            }

            guard best.count < limit, needle.count >= 4, wordRanges.contains(where: { $0.count >= 4 }) else {
                return best.map(\.0)
            }

            let unicodeWords = bytes.contains { $0 >= 0x80 } ? wordRanges.map { Fuzzy.Word(Array(bytes[$0])) } : []
            if !unicodeWords.isEmpty && !unicodeWords.contains(where: \.allowsTypo) { return best.map(\.0) }
            func isTypo(_ text: UnsafeBufferPointer<UInt8>) -> Bool {
                if !unicodeWords.isEmpty { return Fuzzy.match(unicodeWords, in: text) == 0 }
                return Fuzzy.match(bytes, ranges: wordRanges, in: text) == 0
            }
            if unicodeWords.isEmpty && !searchIndex.overflow {
                if wordRanges.count == 1 {
                    let w0 = UnsafeBufferPointer(rebasing: bytes[wordRanges[0]])
                    var fuzzyBits = searchIndex.fuzzyCandidates(for: w0)
                    fuzzyBits.subtract(exactMatched)
                    fuzzyBits.forEachBitDescending { id in
                        let slot = searchIndex.slots[id]
                        if best.count == limit {
                            let w = slot.trailWeight
                            if w < cutoffW1 { return }
                            let lp = logPop(w)
                            if !beatsMin(lp, slot.addressByteCount) { return }
                            visitedSlot(slot, 1, lp)
                        } else {
                            visitedSlot(slot, 1, logPop(slot.trailWeight))
                        }
                    }
                } else {
                    var anyMatch = searchIndex.allLive
                    for r in wordRanges {
                        let w = UnsafeBufferPointer(rebasing: bytes[r])
                        var wordBits = searchIndex.allLive
                        var narrowed = false
                        if w.count >= 3 {
                            _ = searchIndex.narrowByTrigrams(w, into: &wordBits, narrowed: &narrowed)
                        }
                        if w.count >= 4 {
                            wordBits.formUnion(searchIndex.fuzzyCandidates(for: w))
                        }
                        anyMatch.formIntersection(wordBits)
                        if anyMatch.isEmpty { break }
                    }
                    anyMatch.subtract(exactMatched)
                    anyMatch.forEachBitDescending { id in
                        let slot = searchIndex.slots[id]
                        if best.count == limit {
                            let w = slot.trailWeight
                            if w < cutoffW1 { return }
                            let lp = logPop(w)
                            if !beatsMin(lp, slot.addressByteCount) { return }
                            let isSlip = slot.findableUTF8.withUnsafeBufferPointer(isTypo)
                            if isSlip { visitedSlot(slot, 1, lp) }
                        } else {
                            let isSlip = slot.findableUTF8.withUnsafeBufferPointer(isTypo)
                            if isSlip { visitedSlot(slot, 1, logPop(slot.trailWeight)) }
                        }
                    }
                }
            } else {
                for slot in searchIndex.slots where slot.alive {
                    if best.count == limit && slot.trailWeight < cutoffW1 { continue }
                    let isSlip = slot.findableUTF8.withUnsafeBufferPointer(isTypo)
                    if isSlip { visitedSlot(slot, 1, logPop(slot.trailWeight)) }
                }
            }

            if best.count < limit || minScore <= History.knownWeight {
                let kIdx = History.knownIndex
                var mask = kIdx.allMask
                for r in wordRanges where unicodeWords.isEmpty {
                    let w = UnsafeBufferPointer(rebasing: bytes[r])
                    var wordMask = w.count >= 3 ? kIdx.trigramMask(for: w) : kIdx.allMask
                    if w.count >= 4 {
                        wordMask |= kIdx.fuzzyMask(for: w)
                    }
                    mask &= wordMask
                    if mask == 0 { break }
                }
                while mask != 0 {
                    let bit = mask.trailingZeroBitCount
                    mask &= mask &- 1
                    let site = History.knownText[bit]
                    if visitedHosts.contains(site.host) { continue }
                    let isSlip = site.findableUTF8.withUnsafeBufferPointer(isTypo)
                    if isSlip { known(site, 1) }
                }
            }

            return best.map(\.0)
        }
    }

    nonisolated private static func holdsRanges(_ bytes: UnsafeBufferPointer<UInt8>, _ ranges: [Range<Int>], _ findable: [UInt8]) -> Bool {
        findable.withUnsafeBufferPointer { text in
            for r in ranges {
                if !Fuzzy.contains(text, UnsafeBufferPointer(rebasing: bytes[r])) { return false }
            }
            return true
        }
    }

    nonisolated private static func fitShortBuf(_ needle: UnsafeBufferPointer<UInt8>, searchable: [UInt8], hostEndByte: Int) -> Double? {
        searchable.withUnsafeBufferPointer { text in
            if text.count >= needle.count {
                var same = true
                for i in 0..<needle.count {
                    if text[i] != needle[i] { same = false; break }
                }
                if same { return 4 }
            }
            let end = min(hostEndByte, text.count)
            return Fuzzy.startsWord(needle, in: UnsafeBufferPointer(rebasing: text[..<end])) ? 3 : nil
        }
    }

    nonisolated private static func fitFindableRanges(_ bytes: UnsafeBufferPointer<UInt8>, _ ranges: [Range<Int>], findable: [UInt8]) -> Double {
        findable.withUnsafeBufferPointer { text in
            for r in ranges {
                if !Fuzzy.startsWord(UnsafeBufferPointer(rebasing: bytes[r]), in: text) { return 1 }
            }
            return 2
        }
    }

    nonisolated private static func fitRanges(_ bytes: UnsafeBufferPointer<UInt8>, _ ranges: [Range<Int>], searchable: [UInt8], hostEndByte: Int, findable: [UInt8]) -> Double? {
        if let named = fitShortBuf(bytes, searchable: searchable, hostEndByte: hostEndByte) {
            return named
        }
        guard bytes.count >= 3 else { return nil }
        return fitFindableRanges(bytes, ranges, findable: findable)
    }

    func visits(to sites: [String]) -> [String: Int] {
        guard !sites.isEmpty else { return [:] }
        struct Target {
            let site: String
            let host: String
            let dotHost: String
            let path: String
            let hostPath: String
        }
        var hostOnly: [Target] = []
        var withPath: [Target] = []
        for site in Set(sites) {
            let lower = site.lowercased()
            let bare = lower.hasPrefix("www.") ? String(lower.dropFirst(4)) : lower
            let host = bare.split(separator: "/", maxSplits: 1).first.map(String.init) ?? bare
            let path = String(bare.dropFirst(host.count))
            let target = Target(site: site, host: host, dotHost: "." + host, path: path, hostPath: host + path)
            if path.isEmpty { hostOnly.append(target) } else { withPath.append(target) }
        }
        var counts: [String: Int] = [:]
        if !hostOnly.isEmpty {
            for (host, total) in hostVisitTotals {
                for one in hostOnly where host == one.host || host.hasSuffix(one.dotHost) {
                    counts[one.site, default: 0] = min(History.mostVisits, counts[one.site, default: 0] + total)
                }
            }
        }
        if !withPath.isEmpty {
            for visit in visits.values {
                guard let text = pageText[visit.key] else { continue }
                for one in withPath where text.host == one.host || text.host.hasSuffix(one.dotHost) {
                    guard text.searchable.hasPrefix(one.hostPath) else { continue }
                    let rest = text.searchable.dropFirst(one.hostPath.count)
                    guard rest.first.map({ $0 == "/" || $0 == "?" || $0 == "#" }) ?? true else { continue }
                    counts[one.site, default: 0] = min(History.mostVisits, counts[one.site, default: 0] + visit.count)
                }
            }
        }
        return counts
    }

    /// What the field should draw greyed out after the caret: the rest of the
    /// best match, or nothing if it doesn't carry on from what was typed.
    func completion(for typed: String, among options: [Suggestion]) -> String? {
        guard !typed.isEmpty else { return nil }
        // One letter finishes only the top row, and only when it is the
        // front door of a site you have been to: "x" becomes x.com, as in
        // Safari and Chrome (#696). A room inside a site, a name the app
        // merely knows, or a lower row waits for a second letter.
        let single = typed.count == 1
        if single, let first = options.first?.kind, first != .visited { return nil }
        for option in single ? Array(options.prefix(1)) : options {
            for (key, target) in History.endings(of: option) {
                guard key.count >= typed.count else { continue }
                if single, key.contains("/") || key.contains("?") || key.contains("#") { continue }
                let prefix = String(key.prefix(typed.count))
                guard prefix.caseInsensitiveCompare(typed) == .orderedSame else { continue }
                let rest = String(key.dropFirst(typed.count))
                guard let completed = Address.url(from: typed + rest),
                      History.identity(for: completed) == target
                else { continue }
                return rest.isEmpty ? nil : rest
            }
        }
        return nil
    }

    /// Where Return goes once the grey ending has finished the field: the
    /// row it was finished from, at that row's own address, as a click on
    /// the row goes. "youtube" finished as youtube.com from a visit to
    /// www.youtube.com went to https://youtube.com and was sent on by the
    /// site, and YouTube then drew its page as if signed out while a click
    /// on the same row came in signed in. Nil when no row reads exactly as
    /// the field does, and the words are taken as an address as before.
    static func finishedPlace(_ completed: String, among options: [Suggestion]) -> URL? {
        let text = completed.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        let places = options.filter { $0.kind != .open && $0.kind != .elsewhere && !$0.kind.isCommand && $0.tab == nil }
        // The order the ending was looked for in: history, then bookmarks.
        for option in places.filter({ $0.kind != .bookmark }) + places.filter({ $0.kind == .bookmark }) {
            for (key, target) in endings(of: option) where key.caseInsensitiveCompare(text) == .orderedSame {
                guard let typed = Address.url(from: key), identity(for: typed) == target else { continue }
                return option.url
            }
        }
        return nil
    }

    /// What a row can be finished as, and the page that has to come of it.
    /// Its address as shown; and for a www site, the name without the www,
    /// as the field always finished it: "app" still becomes apple.com, and
    /// the site sends you on to its www. Only the www is let go of: the
    /// scheme, the port and the path's case still have to come out the same.
    private static func endings(of option: Suggestion) -> [(String, String)] {
        var found = [(option.key, identity(for: option.url))]
        if option.key.lowercased().hasPrefix("www."),
           var parts = URLComponents(url: option.url, resolvingAgainstBaseURL: false),
           let host = parts.host, host.lowercased().hasPrefix("www.") {
            parts.host = String(host.dropFirst(4))
            if let bare = parts.url { found.append((String(option.key.dropFirst(4)), identity(for: bare))) }
        }
        return found
    }

    nonisolated private static func score(_ visit: Visit, now: Date) -> Double {
        let days = max(0, now.timeIntervalSince(visit.last) / 86_400)
        return Double(visit.count) * exp(-days / 30)
    }

    /// Highest score first. Each page is scored once, not on every compare.
    nonisolated private static func ranked<S: Sequence>(_ visits: S, now: Date) -> [Visit] where S.Element == Visit {
        visits.map { ($0, score($0, now: now)) }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    private func strip(_ typed: String) -> String { History.stripped(typed) }

    // MARK: - the file

    private var file: URL { Store.file(fileName).standardizedFileURL }

    private func load(read: @escaping @Sendable (URL) -> Data?) {
        let job = HistoryLoad()
        loading = job
        let file = file, epoch = epoch, mostVisits = History.mostVisits
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            job.finish(History.read(file, epoch: epoch, mostVisits: mostVisits, read: read))
            DispatchQueue.main.async { [weak self] in self?.loaded(job) }
        }
    }

    nonisolated private static func read(_ file: URL, epoch: Date, mostVisits: Int, read: (URL) -> Data?) -> LoadedHistory {
        var result = LoadedHistory()
        guard let data = read(file) else { return result }
        guard let list = try? JSONDecoder().decode([Visit].self, from: data) else {
            result.corrupt = true
            return result
        }
        // Keys written by an older Search can meet under the new rule:
        // they are merged, never trusted to be unique.
        var loaded = Dictionary(list.map { saved in
            var visit = saved
            // A count from a file edited by hand is held to a sane range,
            // so adding to it can't overflow.
            visit.count = min(max(visit.count, 0), mostVisits)
            if let url = URL(string: visit.url) {
                // An address kept with a name and password in it, by a Search
                // from before they were taken off, loses them here.
                if let clean = History.kept(url), clean.absoluteString != visit.url {
                    visit.url = clean.absoluteString
                    result.cleaned = true
                }
                visit.key = History.identity(for: url)
            }
            return (visit.key, visit)
        }, uniquingKeysWith: { History.merged($0, $1, mostVisits: mostVisits) })
        History.rehomeCredits(&loaded, mostVisits: mostVisits)
        result.visits = loaded
        for visit in loaded.values {
            guard let url = URL(string: visit.url) else { continue }
            var text = History.pageText(for: url, title: visit.title)
            text.weight = Double(visit.count) * exp(visit.last.timeIntervalSince(epoch) / History.fading)
            text.visitCount = visit.count
            for prefix in text.trail { result.weights[prefix, default: 0] += text.weight }
            result.pageText[visit.key] = text
            if !text.host.isEmpty { result.visitedHosts.insert(text.host) }
        }
        return result
    }

    private func loaded(_ job: HistoryLoad) {
        guard loading === job else { return }
        let result = job.result()
        loading = nil
        guard !retired else { duringLoad = []; return }
        if result.corrupt { Store.quarantine(file) }
        publishingLoad = true
        pageText = result.pageText
        weights = result.weights
        visitedHosts = result.visitedHosts
        visits = result.visits
        var counts: [String: Int] = [:]
        var totals: [String: Int] = [:]
        for (key, text) in pageText where !text.host.isEmpty {
            counts[text.host, default: 0] += 1
            if let v = visits[key] { totals[text.host, default: 0] += v.count }
        }
        hostCounts = counts
        hostVisitTotals = totals
        dirtyTitleKeys.removeAll()
        searchIndex.rebuild(visits: visits, pageText: pageText, weights: weights)
        let pending = duringLoad
        duringLoad = []
        for change in pending { change(self) }
        publishingLoad = false
        objectWillChange.send()
        noteRecent()
        if result.cleaned || owed { save() }
    }

    /// The same page twice: its visits added up, the latest date, and a
    /// title if either had one.
    nonisolated private static func merged(_ a: Visit, _ b: Visit, mostVisits: Int) -> Visit {
        var kept = a.last >= b.last ? a : b
        kept.count = min(mostVisits, a.count.addingReportingOverflow(b.count).overflow ? mostVisits : a.count + b.count)
        if kept.title.isEmpty { kept.title = a.last >= b.last ? b.title : a.title }
        return kept
    }

    /// Before 1.0.4, every deep page also credited https:// and its host
    /// without www, whatever the scheme, port or www the page was on. Such a
    /// credit, with no title and nothing else on its own origin, moves to the
    /// front door its pages actually used: left where it was, it would be
    /// offered next to the one new visits credit, the same site twice.
    nonisolated private static func rehomeCredits(_ visits: inout [String: Visit], mostVisits: Int) {
        // Visits per front door, by host without www, from the deeper pages.
        var doors: [String: [String: Int]] = [:]
        var homes: [String: URL] = [:]
        for visit in visits.values {
            guard let url = URL(string: visit.url), let host = url.host()?.lowercased(),
                  !(url.path().isEmpty || url.path() == "/"),
                  let home = homepage(of: url)
            else { continue }
            let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
            let door = identity(for: home)
            doors[bare, default: [:]][door, default: 0] += visit.count
            homes[door] = home
        }
        for (key, credit) in visits {
            guard credit.title.isEmpty,
                  let url = URL(string: credit.url),
                  url.scheme == "https", url.port == nil, url.query() == nil,
                  url.path().isEmpty || url.path() == "/",
                  let host = url.host()?.lowercased(), !host.hasPrefix("www."),
                  let used = doors[host], used[key] == nil,
                  let door = used.max(by: { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value })?.key,
                  let doorURL = homes[door]
            else { continue }
            visits[key] = nil
            let moved = Visit(url: doorURL.absoluteString, key: door, title: "", count: credit.count, last: credit.last)
            visits[door] = visits[door].map { merged($0, moved, mostVisits: mostVisits) } ?? moved
        }
    }

    /// Coalesced: a busy minute of browsing writes the file once, not thirty
    /// times, and never on the main thread.
    private func save() {
        owed = true
        guard !pausing, !retired else { return }
        pausing = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.pausing = false
            self?.write(now: false)
        }
    }

    /// Quitting: whatever the file doesn't have yet — the write still waiting
    /// out `save`'s pause, a title that changed since — made before the
    /// process ends rather than never.
    func flush() {
        if let loading { loaded(loading) }
        write(now: true)
    }

    /// Whatever the file holds, read in now if it is still being read: for
    /// an export, which must not save a space's history half-loaded (or
    /// empty, the first time it is asked for).
    func settleLoad() {
        if let loading { loaded(loading) }
    }

    private func write(now: Bool) {
        guard loading == nil else { return }
        guard owed else { return }
        owed = false
        guard !retired else { return }
        let date = Date()
        // A cap, so the file can't grow without end. What goes is what has
        // been visited least and longest ago. Memory also keeps its newest
        // places through a session (see `prune`), so the file cuts to the cap
        // by score on its own.
        let snapshot = visits
        Disk.write(file, now: now) {
            let list = Array(History.ranked(snapshot.values, now: date).prefix(History.cap))
            return try? JSONEncoder().encode(list)
        }
    }

    /// Somewhere to start on the first day, before there is any history to go
    /// on. Ranked below anything actually visited, and dropped from the list
    /// the moment you have been there yourself.
    private static let known: [(String, String)] = [
        ("google.com", "Google"), ("mail.google.com", "Gmail"),
        ("drive.google.com", "Google Drive"), ("calendar.google.com", "Google Calendar"),
        ("maps.google.com", "Google Maps"), ("youtube.com", "YouTube"),
        ("github.com", "GitHub"), ("figma.com", "Figma"), ("vercel.com", "Vercel"),
        ("notion.so", "Notion"), ("linear.app", "Linear"), ("slack.com", "Slack"),
        ("discord.com", "Discord"), ("x.com", "X"), ("linkedin.com", "LinkedIn"),
        ("instagram.com", "Instagram"), ("reddit.com", "Reddit"),
        ("news.ycombinator.com", "Hacker News"), ("stackoverflow.com", "Stack Overflow"),
        ("claude.ai", "Claude"), ("chatgpt.com", "ChatGPT"),
        ("dribbble.com", "Dribbble"), ("behance.net", "Behance"),
        ("awwwards.com", "Awwwards"), ("mobbin.com", "Mobbin"),
        ("siteinspire.com", "SiteInspire"), ("are.na", "Are.na"),
        ("pinterest.com", "Pinterest"), ("framer.com", "Framer"),
        ("webflow.com", "Webflow"), ("developer.apple.com", "Apple Developer"),
        ("swift.org", "Swift"), ("npmjs.com", "npm"), ("supabase.com", "Supabase"),
        ("stripe.com", "Stripe"), ("shopify.com", "Shopify"),
        ("cloudflare.com", "Cloudflare"), ("netlify.com", "Netlify"),
        ("apple.com", "Apple"), ("spotify.com", "Spotify"), ("netflix.com", "Netflix"),
        ("wikipedia.org", "Wikipedia"), ("deepl.com", "DeepL"), ("loom.com", "Loom"),
        ("amazon.fr", "Amazon"), ("leboncoin.fr", "leboncoin"), ("lemonde.fr", "Le Monde"),
    ]

    private struct KnownEntry {
        let host: String
        let hostByteCount: Int
        let title: String
        let hostUTF8: [UInt8]
        let findableUTF8: [UInt8]
    }

    private struct KnownIndex {
        let allMask: UInt64
        let hostStartMask: [UInt64]
        let trigrams: [UInt32: UInt64]
        let vocabByFirstByte: [[(bytes: [UInt8], mask: UInt64)]]

        func trigramMask(for word: UnsafeBufferPointer<UInt8>) -> UInt64 {
            let len = word.count
            guard len >= 3 else { return allMask }
            let last = len - 3
            var mask = allMask
            var i = 0
            let step = len <= 6 ? 1 : 2
            while true {
                let tri = (UInt32(word[i]) << 16) | (UInt32(word[i + 1]) << 8) | UInt32(word[i + 2])
                guard let bits = trigrams[tri] else { return 0 }
                mask &= bits
                if mask == 0 || i == last { break }
                i = min(last, i + step)
            }
            return mask
        }

        func fuzzyMask(for word: UnsafeBufferPointer<UInt8>) -> UInt64 {
            let allowed = Fuzzy.allowedDistance(for: word.count)
            guard allowed > 0 else { return 0 }
            let minLen = max(2, word.count - allowed)
            let b0 = word[0]
            let b1 = word[1]
            var mask: UInt64 = 0
            for entry in vocabByFirstByte[Int(b0)] {
                guard entry.bytes.count >= minLen, Fuzzy.nearlyWord(word, entry.bytes, allowed: allowed) else { continue }
                mask |= entry.mask
            }
            if b1 != b0 {
                for entry in vocabByFirstByte[Int(b1)] {
                    guard entry.bytes.count >= minLen, entry.bytes[1] == b0, Fuzzy.nearlyWord(word, entry.bytes, allowed: allowed) else { continue }
                    mask |= entry.mask
                }
            }
            return mask
        }
    }

    private static let knownText: [KnownEntry] = known.map { host, title in
        let findable = title.lowercased() + " " + host
        return KnownEntry(
            host: host,
            hostByteCount: host.utf8.count,
            title: title,
            hostUTF8: Array(host.utf8),
            findableUTF8: Array(findable.utf8)
        )
    }

    private static let knownIndex: KnownIndex = {
        var allMask: UInt64 = 0
        var hostStartMask = [UInt64](repeating: 0, count: 256)
        var trigrams: [UInt32: UInt64] = [:]
        var wordMasks: [[UInt8]: UInt64] = [:]
        for (bit, entry) in knownText.enumerated() {
            let m = UInt64(1) &<< bit
            allMask |= m
            var prevWord = false
            for b in entry.hostUTF8 {
                let isWord = Fuzzy.inWord(b)
                if isWord && !prevWord { hostStartMask[Int(b)] |= m }
                prevWord = isWord
            }
            let bytes = entry.findableUTF8
            let count = bytes.count
            if count >= 3 {
                for i in 0..<(count - 2) {
                    let tri = (UInt32(bytes[i]) << 16) | (UInt32(bytes[i + 1]) << 8) | UInt32(bytes[i + 2])
                    trigrams[tri, default: 0] |= m
                }
            }
            var start = 0
            while start < count {
                guard Fuzzy.inWord(bytes[start]) else { start += 1; continue }
                var end = start + 1
                while end < count, Fuzzy.inWord(bytes[end]) { end += 1 }
                if end - start >= 2 {
                    wordMasks[Array(bytes[start..<end]), default: 0] |= m
                }
                start = end
            }
        }
        var vocab = [[(bytes: [UInt8], mask: UInt64)]](repeating: [], count: 256)
        for (word, mask) in wordMasks {
            vocab[Int(word[0])].append((bytes: word, mask: mask))
        }
        return KnownIndex(allMask: allMask, hostStartMask: hostStartMask, trigrams: trigrams, vocabByFirstByte: vocab)
    }()
}
