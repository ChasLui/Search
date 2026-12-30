import Foundation

// What was open last time. A list of addresses and their names, and which one
// you were looking at — nothing else, because everything else is either on the
// page or in the history file next door.

enum Session {
    struct Entry: Codable {
        var url: String
        var title: String
        var pin: String?
        /// The name you gave the tab, when you gave it one.
        var name: String?
        /// A pin's own page, the one it was pinned at (see Browser.goHome).
        var home: String?
        /// The group this ordinary tab belongs to, if any.
        var groupID: UUID? = nil
        /// A pin's identity, the same in every window (see Pins.swift).
        var pinID: UUID? = nil
        /// When you last left the tab, so tabs that close themselves count
        /// the night Search was quit (see Closing.swift). Nil in sessions
        /// written before then: those tabs start counting at launch.
        var touched: Date? = nil
        /// When it was last let go of (Tab.letGo). Nil when it never was.
        var letGo: Date? = nil
        /// A pin kept as a row (see Tab.listed). Nil for a square.
        var listed: Bool? = nil
        /// Silenced by hand from the tab's speaker or menu. False in sessions
        /// written before tabs could keep it.
        var muted: Bool = false
        /// A closed window's tab's own history, held while ⇧⌘T can still
        /// bring the window back (Windows.closed). Never written: it can
        /// hold what was typed into the page, and is left out of the keys.
        var keepsake: Browser.Keepsake? = nil
        /// An open tab's identity, the same in every window, while Settings ›
        /// Tabs › Same tabs in every window is on (see Twins.swift). Nil, and
        /// so not written, otherwise.
        var twinID: UUID? = nil

        /// The id of the tab this entry is, while it sits in a small window
        /// (Browser.openInLittleWindow). Closing that window takes out this
        /// entry and no other: two tabs can have the same address.
        var lifted: UUID? = nil
        /// A pin never looked at: `touched` is only when its tab was made, no
        /// look for a folded folder's peek to go by (see FolderPeek). Nil,
        /// and so not written, for every other tab and in older sessions.
        var unseen: Bool? = nil

        enum CodingKeys: String, CodingKey { case url, title, pin, name, home, groupID, pinID, touched, letGo, listed, muted, twinID, lifted, unseen }
    }

    struct Shape: Codable {
        var tabs: [Entry]
        var active: Int
        /// Nil in sessions written before tab groups existed. Written whether
        /// or not groups are turned on, so turning them off loses nothing.
        var groups: [TabGroup]? = nil
        /// Indices in `tabs`, so restored tabs can have new live identities.
        /// Written whether or not Split View is on, as groups are.
        var splits: [Split] = []
    }

    /// A split (see TabSplit), its pages by their place in `tabs`.
    struct Split: Codable {
        var tabs: [Int]
        var axis: TabSplit.Axis = .horizontal
        var sizes: [Double]
        /// The page last focused, by its place in `tabs`.
        var focused: Int?
        /// Pages stacked as well as side by side (TabSplit.lanes): how many
        /// each lane holds, and each page's share of its lane. Written only
        /// for those, so a row of pages is written as it always was, and a
        /// version that doesn't know them reads one as pages side by side.
        var lanes: [Int]? = nil
        var across: [Double]? = nil
    }

    /// The first space's is the session there always was; each other space
    /// keeps its own beside it.
    private static func file(_ space: UUID) -> URL {
        Store.file(space == Space.firstID ? "session.json" : "session-\(space.uuidString).json")
    }

    /// What a readable session file says after a fresh start. Its window's
    /// copy in windows.json may be older, even when this file is now empty.
    struct FreshRow {
        let hasUnpinnedTabs: Bool
        /// An older mirrored row must not publish these loose tabs back after launch.
        let discardedTwins: Set<UUID>
    }

    /// Settings › General › Start with a fresh window, at launch, before any
    /// window reads its row: each space's file keeps what you said to keep,
    /// as tabs that close themselves count it (see Closing.swift) — its
    /// pins, their letters, names, homes, whole; the tabs in its groups,
    /// with the groups (Arc's folders come in as groups, and a folder is
    /// never last time's leftovers); and a tab you named — and nothing else.
    /// A Split View pair stays only when both its pages do. No tab is marked
    /// as in front, so the window opens on an empty tab beside the pins (see
    /// Browser.restoreSession).
    static func startFresh(spaces: [UUID], mirroring: Bool) -> [UUID: FreshRow] {
        var rows: [UUID: FreshRow] = [:]
        for space in spaces {
            guard let shape = readIfPresent(space: space) else { continue }
            let left = fresh(shape)
            let discardedTwins = mirroring
                ? Set(shape.tabs.compactMap(\.twinID)).subtracting(left.tabs.compactMap(\.twinID)) : []
            rows[space] = FreshRow(hasUnpinnedTabs: left.tabs.contains { $0.pin == nil }, discardedTwins: discardedTwins)
            if left.tabs.count != shape.tabs.count || shape.active >= 0 {
                write(now: true, space: space, left)
            }
        }
        return rows
    }

    /// A row as a fresh start leaves it (see startFresh).
    static func fresh(_ shape: Shape, discardingTwins: Set<UUID> = []) -> Shape {
        let groups = shape.groups ?? []
        let grouped = Set(groups.map(\.id))
        var places: [Int: Int] = [:]
        places.reserveCapacity(shape.tabs.count)
        var tabs: [Entry] = []
        tabs.reserveCapacity(shape.tabs.count)
        var usedGroups = Set<UUID>()
        for (index, entry) in shape.tabs.enumerated() {
            let inGroup = entry.groupID.map(grouped.contains) == true
            let kept = entry.pin != nil || entry.name != nil || inGroup
            guard kept, entry.twinID.map(discardingTwins.contains) != true else { continue }
            places[index] = tabs.count
            tabs.append(entry)
            if inGroup, let gid = entry.groupID { usedGroups.insert(gid) }
        }
        let keptGroups = groups.filter { usedGroups.contains($0.id) }
        let splits = shape.splits.compactMap { pair -> Split? in
            let moved = pair.tabs.compactMap { places[$0] }
            guard moved.count == pair.tabs.count else { return nil }
            var kept = pair
            kept.tabs = moved
            kept.focused = pair.focused.flatMap { places[$0] }
            return kept
        }
        return Shape(tabs: tabs, active: -1, groups: keptGroups.isEmpty ? nil : keptGroups, splits: splits)
    }

    /// A space deleted: its file set aside in Backups (see Backups.Going),
    /// so tabs a sync took away, or a slip, can still be found.
    static func erase(space: UUID, _ going: Backups.Going) {
        guard space != Space.firstID else { return }
        Backups.setAside(file(space), going)
    }

    static func read(space: UUID = Space.firstID) -> Shape {
        readIfPresent(space: space) ?? Shape(tabs: [], active: 0)
    }

    private static func readIfPresent(space: UUID) -> Shape? {
        let file = file(space)
        guard let data = try? Data(contentsOf: file) else { return nil }
        guard let shape = try? JSONDecoder().decode(Shape.self, from: data) else {
            // A file that's there but won't decode is not the same as no
            // file: something wrote it, and overwriting it on the next save
            // without a trace is how yesterday's tabs actually disappear.
            // Set aside, and the newest copy kept that reads (Backups)
            // brought back in its place.
            let kept = Store.recover(file) { (try? JSONDecoder().decode(Shape.self, from: $0)) != nil }
            return kept.flatMap { try? JSONDecoder().decode(Shape.self, from: $0) }
        }
        return shape
    }

    static func encode(_ shape: Shape) -> Data? {
        var out: [UInt8] = []
        out.reserveCapacity(max(64, shape.tabs.count * 128))
        guard SessionJSON.appendShape(shape, to: &out) else { return try? JSONEncoder().encode(shape) }
        return Data(out)
    }

    static func write(now: Bool = false, space: UUID = Space.firstID, _ shape: Shape) {
        Disk.write(file(space), now: now) { Session.encode(shape) }
    }
}

// The groups are the one part of the file an older or newer version may not
// agree on, so they are read leniently: a value that doesn't make sense is
// taken for no groups at all, never for a file that won't decode. That would
// put the whole session in quarantine and bring back not a single tab. An
// older version reading this file skips both keys, as JSONDecoder skips any
// key it isn't asked for. In extensions, so the memberwise initialisers stay.

extension Session.Entry {
    private enum Keys: String, CodingKey { case url, title, pin, name, home, groupID, pinID, touched, letGo, listed, muted, twinID, lifted, unseen }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        url = try c.decode(String.self, forKey: .url)
        title = try c.decode(String.self, forKey: .title)
        pin = try c.decodeIfPresent(String.self, forKey: .pin)
        name = try c.decodeIfPresent(String.self, forKey: .name)
        home = try c.decodeIfPresent(String.self, forKey: .home)
        groupID = try? c.decodeIfPresent(UUID.self, forKey: .groupID)
        pinID = try? c.decodeIfPresent(UUID.self, forKey: .pinID)
        touched = try? c.decodeIfPresent(Date.self, forKey: .touched)
        letGo = try? c.decodeIfPresent(Date.self, forKey: .letGo)
        listed = try? c.decodeIfPresent(Bool.self, forKey: .listed)
        muted = (try? c.decodeIfPresent(Bool.self, forKey: .muted)) ?? false
        twinID = try? c.decodeIfPresent(UUID.self, forKey: .twinID)
        lifted = try? c.decodeIfPresent(UUID.self, forKey: .lifted)
        unseen = try? c.decodeIfPresent(Bool.self, forKey: .unseen)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(url, forKey: .url)
        try c.encode(title, forKey: .title)
        if let pin { try c.encode(pin, forKey: .pin) }
        if let name { try c.encode(name, forKey: .name) }
        if let home { try c.encode(home, forKey: .home) }
        if let groupID { try c.encode(groupID, forKey: .groupID) }
        if let pinID { try c.encode(pinID, forKey: .pinID) }
        if let touched { try c.encode(touched, forKey: .touched) }
        if let letGo { try c.encode(letGo, forKey: .letGo) }
        if let listed { try c.encode(listed, forKey: .listed) }
        try c.encode(muted, forKey: .muted)
        if let twinID { try c.encode(twinID, forKey: .twinID) }
        if let lifted { try c.encode(lifted, forKey: .lifted) }
        if let unseen { try c.encode(unseen, forKey: .unseen) }
    }
}

extension Session.Shape {
    private enum Keys: String, CodingKey { case tabs, active, groups, splits }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        tabs = try c.decode([Session.Entry].self, forKey: .tabs)
        active = try c.decode(Int.self, forKey: .active)
        groups = try? c.decodeIfPresent([TabGroup].self, forKey: .groups)
        splits = (try? c.decodeIfPresent([Session.Split].self, forKey: .splits)) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(tabs, forKey: .tabs)
        try c.encode(active, forKey: .active)
        if let groups { try c.encode(groups, forKey: .groups) }
        try c.encode(splits, forKey: .splits)
    }
}

extension Session.Split {
    private enum Keys: String, CodingKey { case tabs, axis, sizes, focused, left, right, fraction, lanes, across }

    /// Leniently: an axis this version doesn't know is drawn side by side,
    /// and the first shape Split View was written in on main — a left, a
    /// right and a fraction — still reads.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        if let tabs = try? c.decode([Int].self, forKey: .tabs) {
            self.tabs = tabs
            sizes = (try? c.decode([Double].self, forKey: .sizes)) ?? TabSplit.even(tabs.count)
        } else {
            let left = try c.decode(Int.self, forKey: .left)
            let right = try c.decode(Int.self, forKey: .right)
            let fraction = (try? c.decode(Double.self, forKey: .fraction)) ?? 0.5
            tabs = [left, right]
            sizes = [fraction, 1 - fraction]
        }
        axis = (try? c.decodeIfPresent(TabSplit.Axis.self, forKey: .axis)) ?? .horizontal
        focused = try? c.decodeIfPresent(Int.self, forKey: .focused)
        lanes = try? c.decodeIfPresent([Int].self, forKey: .lanes)
        across = try? c.decodeIfPresent([Double].self, forKey: .across)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(tabs, forKey: .tabs)
        try c.encode(axis, forKey: .axis)
        try c.encode(sizes, forKey: .sizes)
        if let focused { try c.encode(focused, forKey: .focused) }
        try c.encodeIfPresent(lanes, forKey: .lanes)
        try c.encodeIfPresent(across, forKey: .across)
    }
}

enum SessionJSON {
    private static let hex: [UInt8] = [
        0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
        0x38, 0x39, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46
    ]
    private static let trueBytes: [UInt8] = [0x74, 0x72, 0x75, 0x65]
    private static let falseBytes: [UInt8] = [0x66, 0x61, 0x6C, 0x73, 0x65]
    private static let keyTabs: [UInt8] = Array(#""tabs":"#.utf8)
    private static let keyActive: [UInt8] = Array(#","active":"#.utf8)
    private static let keyGroups: [UInt8] = Array(#","groups":"#.utf8)
    private static let keySplits: [UInt8] = Array(#","splits":"#.utf8)
    private static let keyURL: [UInt8] = Array(#""url":"#.utf8)
    private static let keyTitle: [UInt8] = Array(#","title":"#.utf8)
    private static let keyPin: [UInt8] = Array(#","pin":"#.utf8)
    private static let keyName: [UInt8] = Array(#","name":"#.utf8)
    private static let keyHome: [UInt8] = Array(#","home":"#.utf8)
    private static let keyGroupID: [UInt8] = Array(#","groupID":"#.utf8)
    private static let keyPinID: [UInt8] = Array(#","pinID":"#.utf8)
    private static let keyTouched: [UInt8] = Array(#","touched":"#.utf8)
    private static let keyLetGo: [UInt8] = Array(#","letGo":"#.utf8)
    private static let keyListed: [UInt8] = Array(#","listed":"#.utf8)
    private static let keyMuted: [UInt8] = Array(#","muted":"#.utf8)
    private static let keyTwinID: [UInt8] = Array(#","twinID":"#.utf8)
    private static let keyLifted: [UInt8] = Array(#","lifted":"#.utf8)
    private static let keyUnseen: [UInt8] = Array(#","unseen":"#.utf8)
    private static let keyID: [UInt8] = Array(#""id":"#.utf8)
    private static let keyCollapsed: [UInt8] = Array(#","collapsed":"#.utf8)
    private static let keyColour: [UInt8] = Array(#","colour":"#.utf8)
    private static let keyAxis: [UInt8] = Array(#","axis":"#.utf8)
    private static let keySizes: [UInt8] = Array(#","sizes":"#.utf8)
    private static let keyFocused: [UInt8] = Array(#","focused":"#.utf8)
    private static let keyLanes: [UInt8] = Array(#","lanes":"#.utf8)
    private static let keyAcross: [UInt8] = Array(#","across":"#.utf8)
    private static let axisHorizontal: [UInt8] = Array(#""horizontal""#.utf8)
    private static let axisVertical: [UInt8] = Array(#""vertical""#.utf8)

    @inline(__always)
    static func appendBool(_ value: Bool, to out: inout [UInt8]) {
        out.append(contentsOf: value ? trueBytes : falseBytes)
    }

    @inline(__always)
    static func appendInt(_ value: Int, to out: inout [UInt8]) {
        if value == 0 {
            out.append(0x30)
            return
        }
        var magnitude: UInt
        if value < 0 {
            out.append(0x2D)
            magnitude = 0 &- UInt(bitPattern: value)
        } else {
            magnitude = UInt(bitPattern: value)
        }
        var digits: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                     UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) = (
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
        )
        withUnsafeMutableBytes(of: &digits) { raw in
            var idx = 20
            while magnitude > 0 {
                idx -= 1
                raw[idx] = 0x30 &+ UInt8(magnitude % 10)
                magnitude /= 10
            }
            out.append(contentsOf: raw[idx..<20])
        }
    }

    @inline(__always)
    static func appendDouble(_ value: Double, to out: inout [UInt8]) -> Bool {
        guard value.isFinite else { return false }
        out.append(contentsOf: String(value).utf8)
        return true
    }

    @inline(__always)
    static func appendUUID(_ uuid: UUID, to out: inout [UInt8]) {
        var raw = uuid.uuid
        out.append(0x22)
        withUnsafeBytes(of: &raw) { bytes in
            for i in 0..<16 {
                if i == 4 || i == 6 || i == 8 || i == 10 { out.append(0x2D) }
                let b = bytes[i]
                out.append(hex[Int(b >> 4)])
                out.append(hex[Int(b & 0x0F)])
            }
        }
        out.append(0x22)
    }

    static func appendString(_ value: String, to out: inout [UInt8]) {
        out.append(0x22)
        let handled: Bool = value.utf8.withContiguousStorageIfAvailable { buf -> Bool in
            var start = 0
            let count = buf.count
            var i = 0
            while i < count {
                let b = buf[i]
                if b < 0x20 || b == 0x22 || b == 0x5C {
                    if i > start { out.append(contentsOf: buf[start..<i]) }
                    appendEscapedByte(b, to: &out)
                    start = i + 1
                }
                i += 1
            }
            if start < count { out.append(contentsOf: buf[start..<count]) }
            return true
        } ?? false
        if !handled {
            for b in value.utf8 {
                if b < 0x20 || b == 0x22 || b == 0x5C {
                    appendEscapedByte(b, to: &out)
                } else {
                    out.append(b)
                }
            }
        }
        out.append(0x22)
    }

    @inline(__always)
    private static func appendEscapedByte(_ b: UInt8, to out: inout [UInt8]) {
        out.append(0x5C)
        switch b {
        case 0x22: out.append(0x22)
        case 0x5C: out.append(0x5C)
        case 0x08: out.append(0x62)
        case 0x0C: out.append(0x66)
        case 0x0A: out.append(0x6E)
        case 0x0D: out.append(0x72)
        case 0x09: out.append(0x74)
        default:
            out.append(0x75)
            out.append(0x30)
            out.append(0x30)
            out.append(hex[Int(b >> 4)])
            out.append(hex[Int(b & 0x0F)])
        }
    }

    static func appendKey(_ key: StaticString, first: Bool, to out: inout [UInt8]) {
        if !first { out.append(0x2C) }
        out.append(0x22)
        key.withUTF8Buffer { out.append(contentsOf: $0) }
        out.append(0x22)
        out.append(0x3A)
    }

    static func appendShape(_ shape: Session.Shape, to out: inout [UInt8]) -> Bool {
        out.append(0x7B)
        out.append(contentsOf: keyTabs)
        out.append(0x5B)
        for (index, entry) in shape.tabs.enumerated() {
            if index > 0 { out.append(0x2C) }
            out.append(0x7B)
            out.append(contentsOf: keyURL)
            appendString(entry.url, to: &out)
            out.append(contentsOf: keyTitle)
            appendString(entry.title, to: &out)
            if let pin = entry.pin {
                out.append(contentsOf: keyPin)
                appendString(pin, to: &out)
            }
            if let name = entry.name {
                out.append(contentsOf: keyName)
                appendString(name, to: &out)
            }
            if let home = entry.home {
                out.append(contentsOf: keyHome)
                appendString(home, to: &out)
            }
            if let groupID = entry.groupID {
                out.append(contentsOf: keyGroupID)
                appendUUID(groupID, to: &out)
            }
            if let pinID = entry.pinID {
                out.append(contentsOf: keyPinID)
                appendUUID(pinID, to: &out)
            }
            if let touched = entry.touched {
                out.append(contentsOf: keyTouched)
                guard appendDouble(touched.timeIntervalSinceReferenceDate, to: &out) else { return false }
            }
            if let letGo = entry.letGo {
                out.append(contentsOf: keyLetGo)
                guard appendDouble(letGo.timeIntervalSinceReferenceDate, to: &out) else { return false }
            }
            if let listed = entry.listed {
                out.append(contentsOf: keyListed)
                appendBool(listed, to: &out)
            }
            out.append(contentsOf: keyMuted)
            appendBool(entry.muted, to: &out)
            if let twinID = entry.twinID {
                out.append(contentsOf: keyTwinID)
                appendUUID(twinID, to: &out)
            }
            if let lifted = entry.lifted {
                out.append(contentsOf: keyLifted)
                appendUUID(lifted, to: &out)
            }
            if let unseen = entry.unseen {
                out.append(contentsOf: keyUnseen)
                appendBool(unseen, to: &out)
            }
            out.append(0x7D)
        }
        out.append(0x5D)
        out.append(contentsOf: keyActive)
        appendInt(shape.active, to: &out)
        if let groups = shape.groups {
            out.append(contentsOf: keyGroups)
            out.append(0x5B)
            for (index, group) in groups.enumerated() {
                if index > 0 { out.append(0x2C) }
                out.append(0x7B)
                out.append(contentsOf: keyID)
                appendUUID(group.id, to: &out)
                out.append(contentsOf: keyName)
                appendString(group.name, to: &out)
                out.append(contentsOf: keyCollapsed)
                appendBool(group.collapsed, to: &out)
                if let colour = group.colour {
                    out.append(contentsOf: keyColour)
                    appendInt(colour, to: &out)
                }
                out.append(0x7D)
            }
            out.append(0x5D)
        }
        out.append(contentsOf: keySplits)
        out.append(0x5B)
        for (index, split) in shape.splits.enumerated() {
            if index > 0 { out.append(0x2C) }
            out.append(0x7B)
            out.append(contentsOf: keyTabs)
            out.append(0x5B)
            for (i, tabIdx) in split.tabs.enumerated() {
                if i > 0 { out.append(0x2C) }
                appendInt(tabIdx, to: &out)
            }
            out.append(0x5D)
            out.append(contentsOf: keyAxis)
            out.append(contentsOf: split.axis == .vertical ? axisVertical : axisHorizontal)
            out.append(contentsOf: keySizes)
            out.append(0x5B)
            for (i, size) in split.sizes.enumerated() {
                if i > 0 { out.append(0x2C) }
                guard appendDouble(size, to: &out) else { return false }
            }
            out.append(0x5D)
            if let focused = split.focused {
                out.append(contentsOf: keyFocused)
                appendInt(focused, to: &out)
            }
            if let lanes = split.lanes {
                out.append(contentsOf: keyLanes)
                out.append(0x5B)
                for (i, lane) in lanes.enumerated() {
                    if i > 0 { out.append(0x2C) }
                    appendInt(lane, to: &out)
                }
                out.append(0x5D)
            }
            if let across = split.across {
                out.append(contentsOf: keyAcross)
                out.append(0x5B)
                for (i, size) in across.enumerated() {
                    if i > 0 { out.append(0x2C) }
                    guard appendDouble(size, to: &out) else { return false }
                }
                out.append(0x5D)
            }
            out.append(0x7D)
        }
        out.append(0x5D)
        out.append(0x7D)
        return true
    }
}
