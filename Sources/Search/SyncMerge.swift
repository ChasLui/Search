import Foundation

// The merge behind Sync (see Sync.swift): plain values in, plain values out,
// nothing read or written here, so every rule can be tested on its own.
//
// What is synced is a flat map of items, key → a small JSON text. Each Mac
// keeps, for every item, the value it last agreed on with a stamp (when it
// was set, in seconds) and the device that set it; a deletion is the same
// entry with no value, a tombstone, so "gone" travels as surely as "changed".
//
// A pass on one Mac:
//   1. stamp: the items as this Mac has them now, compared with what it last
//      agreed (its base). What differs is an edit made here since, stamped
//      later than anything it has seen (so a Mac whose clock runs behind
//      still wins over a value it already saw); what it agreed on and no
//      longer has is a tombstone. A first pass (no base: joining) stamps 0,
//      so what is already in the folder wins where both have the same item
//      and nothing here is lost where only this Mac has it.
//   2. merge: this map and every other Mac's file, item by item, the latest
//      stamp winning, then the device id, then a tombstone, then the larger
//      text — the same answer on every Mac whatever order it reads them in.
//   3. what changed is applied here, and the merged map is the new base and
//      this Mac's own file.
//
// Items this build can't read (a newer Search's, a damaged one) are carried
// along untouched and never turned into tombstones.

struct SyncEntry: Codable, Equatable, Sendable {
    /// The item's JSON; nil for one deleted.
    var v: String?
    /// When it was set, seconds since 1970 — or later, see `SyncMerge.stamp`.
    var t: Double
    /// The device that set it.
    var d: String
}

/// One Mac's file in one scope's folder: only that Mac writes it.
struct SyncFile: Codable, Equatable, Sendable {
    var format: Int
    var device: String
    /// The Mac's name, for Settings to say who was last seen.
    var name: String?
    /// "app", or "profile-<id>": a file in the wrong folder is not read.
    var scope: String
    var written: Double
    var items: [String: SyncEntry]
}

enum SyncMerge {
    /// The file format. A file of another is passed over, not misread.
    static let format = 1
    /// How long a deletion is remembered: a Mac away longer than this may
    /// bring back what was deleted meanwhile, and nothing worse.
    static let tombstoneLife: Double = 365 * 24 * 60 * 60

    /// Whether `a` beats `b` for the same item. Total and the same on every
    /// Mac: two Macs that read the same files agree.
    static func wins(_ a: SyncEntry, over b: SyncEntry) -> Bool {
        if a.t != b.t { return a.t > b.t }
        if a.d != b.d { return a.d > b.d }
        switch (a.v, b.v) {
        case (nil, nil): return false
        case (nil, _): return true
        case (_, nil): return false
        case let (x?, y?): return x > y
        }
    }

    /// Every map's items, the winner of each.
    static func merge(_ maps: [[String: SyncEntry]]) -> [String: SyncEntry] {
        var out: [String: SyncEntry] = [:]
        for map in maps {
            for (key, entry) in map {
                if let held = out[key], !wins(entry, over: held) { continue }
                out[key] = entry
            }
        }
        return out
    }

    /// The items as this Mac has them now (`current`), written over what it
    /// last agreed (`base`). `understood` says which of base's items this
    /// build can read: only those can be found missing and deleted.
    /// `joining`: this Mac's first pass with a folder other Macs already
    /// use — its items are stamped 0, so theirs win where both have one.
    static func stamp(current: [String: String], base: [String: SyncEntry], device: String, now: Double,
                      joining: Bool = false,
                      understood: (String, String) -> Bool = { _, _ in true }) -> [String: SyncEntry] {
        let clock: Double
        if joining {
            clock = 0
        } else {
            var maxT = 0.0
            for entry in base.values where entry.t > maxT { maxT = entry.t }
            clock = max(now, maxT + 0.001)
        }
        var out = base
        for (key, value) in current where base[key]?.v != value {
            out[key] = SyncEntry(v: value, t: clock, d: device)
        }
        var present = [Bool](repeating: false, count: wholeKinds.count)
        var remaining = wholeKinds.count
        for key in current.keys where remaining > 0 {
            for i in wholeKinds.indices where !present[i] && key.hasPrefix(wholeKinds[i]) {
                present[i] = true
                remaining -= 1
                break
            }
        }
        var lost = Set<String>()
        if remaining > 0 {
            var counts = [Int](repeating: 0, count: wholeKinds.count)
            for (key, entry) in base where entry.v != nil {
                for i in wholeKinds.indices where !present[i] && key.hasPrefix(wholeKinds[i]) {
                    counts[i] += 1
                    break
                }
            }
            for i in wholeKinds.indices where !present[i] && counts[i] >= wholeKindFloor {
                lost.insert(wholeKinds[i])
            }
            for (kind, with) in lostWith where lost.contains(with) { lost.insert(kind) }
        }
        let hasLost = !lost.isEmpty
        for (key, entry) in base {
            guard let value = entry.v, current[key] == nil, understood(key, value) else { continue }
            if hasLost, lost.contains(where: { key.hasPrefix($0) }) { continue }
            out[key] = SyncEntry(v: nil, t: clock, d: device)
        }
        return out
    }

    /// One pass, as every Mac runs it: this Mac's items stamped over its
    /// base (nil before its first pass), merged with the other Macs' maps,
    /// old deletions forgotten. What comes back is the new base, this Mac's
    /// file, and — its live items — what this Mac should now have.
    static func pass(current: [String: String], base: [String: SyncEntry]?, theirs: [[String: SyncEntry]],
                     device: String, now: Double,
                     understood: (String, String) -> Bool = { _, _ in true }) -> [String: SyncEntry] {
        let mine = stamp(current: current, base: base ?? [:], device: device, now: now,
                         joining: base == nil && !theirs.isEmpty, understood: understood)
        return prune(merge([mine] + theirs), now: now)
    }

    /// The kinds of item whose vanishing all at once is not taken as their
    /// deletion (see `stamp`), and how many there must have been.
    static let wholeKinds = ["bm:", "kids:", "pin:", "order:pins:", "title:pin:", "space:", "pinfolder:"]
    static let wholeKindFloor = 5
    /// Kinds that go with another: when every pin vanishes at once, which
    /// folder each was in is not deleted either, nor the folders' order
    /// with the folders.
    static let lostWith = ["infolder:": "pin:", "pinfolders:": "pinfolder:"]

    /// The items that are there, without the tombstones.
    static func live(_ map: [String: SyncEntry]) -> [String: String] {
        map.compactMapValues(\.v)
    }

    /// Deletions older than `tombstoneLife` forgotten.
    static func prune(_ map: [String: SyncEntry], now: Double) -> [String: SyncEntry] {
        map.filter { $0.value.v != nil || $0.value.t >= now - tombstoneLife }
    }

    /// Another Mac's file, if it is one this build can read for this scope:
    /// damaged, foreign, other-format and wrong-folder files are nil, and an
    /// entry with a stamp that is not a number is left out.
    private static func threadCodec<T: AnyObject>(_ key: String, make: () -> T) -> T {
        let dict = Thread.current.threadDictionary
        if let existing = dict[key] as? T { return existing }
        let created = make()
        dict[key] = created
        return created
    }

    private static var fileEncoder: JSONEncoder {
        threadCodec("search.sync.fileEncoder") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return encoder
        }
    }

    private static var itemEncoder: JSONEncoder {
        threadCodec("search.sync.itemEncoder") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return encoder
        }
    }

    private static var stateEncoder: JSONEncoder {
        threadCodec("search.sync.stateEncoder") { JSONEncoder() }
    }

    private static var decoder: JSONDecoder {
        threadCodec("search.sync.decoder") { JSONDecoder() }
    }

    static func decode(_ data: Data, scope: String) -> SyncFile? {
        guard var file = try? decoder.decode(SyncFile.self, from: data),
              file.format == format, file.scope == scope, !file.device.isEmpty
        else { return nil }
        file.items = file.items.filter { $0.value.t.isFinite && $0.value.t >= 0 && !$0.value.d.isEmpty }
        return file
    }

    static func decodeState(_ data: Data) -> [String: SyncEntry]? {
        try? decoder.decode([String: SyncEntry].self, from: data)
    }

    static func encodeState(_ map: [String: SyncEntry]) -> Data? {
        try? stateEncoder.encode(map)
    }

    static func encode(_ file: SyncFile) -> Data? {
        try? fileEncoder.encode(file)
    }

    static func text<T: Encodable>(_ value: T) -> String? {
        (try? itemEncoder.encode(value)).flatMap { String(data: $0, encoding: .utf8) }
    }

    static func value<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        try? decoder.decode(type, from: Data(text.utf8))
    }

    static func ordered(_ ids: Set<String>, order: [String], fallback: [String] = []) -> [String] {
        var out: [String] = []
        out.reserveCapacity(ids.count)
        var seen = Set<String>()
        seen.reserveCapacity(ids.count)
        for id in order where ids.contains(id) && seen.insert(id).inserted {
            out.append(id)
        }
        for id in fallback where ids.contains(id) && seen.insert(id).inserted {
            out.append(id)
        }
        if seen.count < ids.count {
            out.append(contentsOf: ids.subtracting(seen).sorted())
        }
        return out
    }
}

// MARK: - what each kind of thing is, as items

/// The parts of a space that sync: what it is called and looks like, and
/// whether it has sign-ins of its own. Never its cookies, sign-ins, tabs
/// or downloads folder. A Mac's own sign-ins stay its own: only the state
/// a space was first synced with goes, as a store can't move with the tabs.
struct SyncedSpace: Codable, Equatable {
    var name: String
    var colour: Int
    var icon: String?
    var sharesSignIns: Bool?
}

/// The parts of a pin that sync. Its title is the page's, which changes as
/// you browse; it goes once, beside it, for a Mac that makes the pin anew.
struct SyncedPin: Codable, Equatable {
    var letter: String
    var home: String
    var name: String?
    var listed: Bool?
}

/// A folder among a space's pinned rows (PinFolders.swift): what it is
/// and where, never how this Mac shows it. Whether it is folded stays on
/// each Mac, and a live folder's posts are fetched by each Mac itself.
struct SyncedPinFolder: Codable, Equatable {
    var name: String
    var parent: UUID?
    var feed: URL?
    var color: Int?
}

extension SyncedPinFolder {
    private enum Keys: String, CodingKey { case name, parent, feed, color }

    /// A color that doesn't read (another type, too large) is None, never
    /// the folder: a folder that doesn't decode would be dropped by the merge.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        name = try c.decode(String.self, forKey: .name)
        parent = try c.decodeIfPresent(UUID.self, forKey: .parent)
        feed = try c.decodeIfPresent(URL.self, forKey: .feed)
        color = try? c.decodeIfPresent(Int.self, forKey: .color)
    }
}

/// A bookmark or a folder (no url), without its place: the folder that
/// holds it lists it.
struct SyncedBookmark: Codable, Equatable {
    var title: String
    var url: String?
}

enum SyncItems {
    // MARK: spaces

    static let spacesOrder = "order:spaces"

    static func spaceKey(_ id: UUID) -> String { "space:" + id.uuidString }

    /// A space's gradient, an item of its own beside the space's: a Search
    /// from before gradients doesn't read it, so it carries it along as it
    /// is and never writes the space back without it (see SyncMerge.stamp).
    /// Only a space with a gradient has one.
    static func gradientKey(_ id: UUID) -> String { "gradient:" + id.uuidString }

    /// How strongly a space's colour or gradient washes the chrome, an item
    /// of its own in the same way: a Search from before strengths carries
    /// it along untouched. Only a space that isn't Subtle has one.
    static func strengthKey(_ id: UUID) -> String { "strength:" + id.uuidString }

    /// One profile's spaces, as items. Whether a space has sign-ins of its
    /// own goes with it when it is first synced; after that each Mac keeps
    /// its own, as a store can't change under another Mac's open tabs.
    static func spaces(_ list: [Space], base: [String: String] = [:]) -> [String: String] {
        var out: [String: String] = [:]
        for space in list {
            let agreed = base[spaceKey(space.id)].flatMap { SyncMerge.value(SyncedSpace.self, $0) }
            let synced = SyncedSpace(name: space.name, colour: space.colour, icon: space.icon,
                                     sharesSignIns: agreed.map(\.sharesSignIns) ?? space.sharesSignIns)
            out[spaceKey(space.id)] = SyncMerge.text(synced)
            if let gradient = space.gradient, gradient.usable { out[gradientKey(space.id)] = SyncMerge.text(gradient) }
            if let strength = space.strength, strength != .subtle { out[strengthKey(space.id)] = SyncMerge.text(strength) }
        }
        if !list.isEmpty { out[spacesOrder] = SyncMerge.text(list.map(\.id.uuidString)) }
        return out
    }

    /// The spaces the merged items say there are: names, colours and icons
    /// as merged, in the merged order; what is only this Mac's — the
    /// downloads folder — kept; whether one has its own sign-ins is kept
    /// from this Mac too, changed only from its menu here. `home` is never
    /// taken away.
    static func applySpaces(_ live: [String: String], to local: [Space], profile: UUID, home: UUID) -> [Space] {
        var found: [String: SyncedSpace] = [:]
        for (key, text) in live where key.hasPrefix("space:") {
            let rawID = String(key.dropFirst(6))
            guard UUID(uuidString: rawID) != nil, let space = SyncMerge.value(SyncedSpace.self, text) else { continue }
            found[rawID] = space
        }
        var localByID: [UUID: Space] = [:]
        localByID.reserveCapacity(local.count)
        for space in local {
            if localByID[space.id] == nil { localByID[space.id] = space }
        }
        var ids = Set(found.keys)
        for space in local where space.id == home || live[spaceKey(space.id)].map({ SyncMerge.value(SyncedSpace.self, $0) == nil }) == true {
            ids.insert(space.id.uuidString)
        }
        let order = live[spacesOrder].flatMap { SyncMerge.value([String].self, $0) } ?? []
        let ordered = SyncMerge.ordered(ids, order: order, fallback: local.map(\.id.uuidString))
        return ordered.compactMap { text -> Space? in
            guard let id = UUID(uuidString: text) else { return nil }
            let existing = localByID[id]
            var space = existing ?? Space(id: id, name: "", colour: 0, profile: profile == Profile.personalID ? nil : profile)
            if let synced = found[text] {
                space.name = synced.name
                space.colour = synced.colour
                space.icon = synced.icon
                if existing == nil { space.sharesSignIns = synced.sharesSignIns }
                space.gradient = live[gradientKey(id)].flatMap { SyncMerge.value(SpaceGradient.self, $0) }.flatMap { $0.usable ? $0 : nil }
                space.strength = live[strengthKey(id)].flatMap(SyncItems.strength).flatMap { $0 == .subtle ? nil : $0 }
            }
            if space.name.isEmpty { space.name = "Space" }
            return space
        }
    }

    /// A strength item's text as one this build knows; nil for one it
    /// doesn't (a newer Search's), which it then carries along untouched.
    static func strength(_ text: String) -> SpaceStrength? {
        SyncMerge.value(String.self, text).flatMap(SpaceStrength.init(rawValue:))
    }

    // MARK: pins

    static let sharedSpace = "shared"

    static func pinKey(_ space: String, _ id: UUID) -> String { "pin:\(space):\(id.uuidString)" }
    static func pinOrder(_ space: String) -> String { "order:pins:\(space)" }
    static func pinTitle(_ id: UUID) -> String { "title:pin:\(id.uuidString)" }

    /// Which folder among the pinned rows a pin is in: an item of its own
    /// beside the pin's, as a space's gradient is, and only for a pin in
    /// one. A Search from before (1.0.16) doesn't read it, so it carries it
    /// along untouched and never deletes it; and its pin items, which have
    /// no folder in them, never take a pin out of its folder. Taken out of
    /// its folder, the pin's item is deleted.
    static func inFolderKey(_ pin: UUID) -> String { "infolder:" + pin.uuidString }

    /// A profile's pins as items: each space's own, and the ones every space
    /// shows. A pin's title is the one already agreed, if there is one.
    static func pins(bySpace: [UUID: [PinDef]], shared: [PinDef], base: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        func add(_ defs: [PinDef], _ space: String, folders: Bool) {
            for def in defs {
                out[pinKey(space, def.id)] = SyncMerge.text(SyncedPin(letter: def.letter, home: def.home, name: def.name, listed: def.listed))
                out[pinTitle(def.id)] = base[pinTitle(def.id)] ?? SyncMerge.text(def.title)
                if folders, let folder = def.folder { out[inFolderKey(def.id)] = SyncMerge.text(folder.uuidString) }
            }
            if !defs.isEmpty { out[pinOrder(space)] = SyncMerge.text(defs.map(\.id.uuidString)) }
        }
        for (space, defs) in bySpace { add(defs, space.uuidString, folders: true) }
        // A pin every space shows is in no folder.
        add(shared, sharedSpace, folders: false)
        return out
    }

    /// The folder the items say a pin is in. This Mac's own pins are in the
    /// items it merged, so no item is a pin taken out of its folder, here
    /// or on another Mac. One this build can't read (a newer Search's)
    /// leaves the pin where it was here.
    static func folder(of id: UUID, _ live: [String: String], local: PinDef?) -> UUID? {
        guard let text = live[inFolderKey(id)] else { return nil }
        guard let folder = SyncMerge.value(String.self, text).flatMap(UUID.init(uuidString:)) else { return local?.folder }
        return folder
    }

    /// The pins the merged items say each of `spaces` has, and the shared
    /// ones. A pin in both the shared list and a space's (shared on one Mac
    /// while edited on another) is shared. Titles: the one agreed, else the
    /// one this Mac had, else the page's address.
    static func applyPins(_ live: [String: String], spaces: [UUID], local: [UUID: [PinDef]], localShared: [PinDef])
        -> (bySpace: [UUID: [PinDef]], shared: [PinDef]) {
        var knownByID: [UUID: PinDef] = [:]
        for list in local.values {
            for def in list where knownByID[def.id] == nil { knownByID[def.id] = def }
        }
        for def in localShared where knownByID[def.id] == nil { knownByID[def.id] = def }
        var pinsBySpaceKey: [String: [String: SyncedPin]] = [:]
        for (key, text) in live where key.hasPrefix("pin:") {
            let rest = key.dropFirst(4)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let spaceKey = String(rest[..<colon])
            let id = String(rest[rest.index(after: colon)...])
            guard UUID(uuidString: id) != nil, let pin = SyncMerge.value(SyncedPin.self, text) else { continue }
            pinsBySpaceKey[spaceKey, default: [:]][id] = pin
        }
        func defs(_ space: String, fallback: [PinDef]) -> [PinDef] {
            let found = pinsBySpaceKey[space] ?? [:]
            guard !found.isEmpty else { return [] }
            let order = live[pinOrder(space)].flatMap { SyncMerge.value([String].self, $0) } ?? []
            return SyncMerge.ordered(Set(found.keys), order: order, fallback: fallback.map(\.id.uuidString)).compactMap { text in
                guard let id = UUID(uuidString: text), let pin = found[text] else { return nil }
                let mine = knownByID[id]
                let title = live[pinTitle(id)].flatMap { SyncMerge.value(String.self, $0) }
                    ?? mine?.title ?? pin.home
                var def = PinDef(id: id, letter: pin.letter, home: pin.home, title: title, name: pin.name, listed: pin.listed)
                if space != sharedSpace { def.folder = folder(of: id, live, local: mine) }
                // Its title the pin's own here, it stays so (see PinDef.titled).
                def.titled = mine?.titled
                // A pinned Split View never syncs: as this Mac has it, or one
                // kept in every space would come apart in every space at
                // each pass (#2663).
                def.pair = mine?.pair
                def.shape = mine?.shape
                return def
            }
        }
        let shared = defs(sharedSpace, fallback: localShared)
        let sharedIDs = Set(shared.map(\.id))
        var bySpace: [UUID: [PinDef]] = [:]
        for space in spaces {
            let own = defs(space.uuidString, fallback: local[space] ?? []).filter { !sharedIDs.contains($0.id) }
            if !own.isEmpty { bySpace[space] = own }
        }
        return (bySpace, shared)
    }

    // MARK: pin folders

    /// A space's pin folder, and the folders' order in that space. New
    /// kinds, so a Search from before them (1.0.16) carries them along
    /// untouched and never deletes them (see `understood`).
    static func pinFolderKey(_ space: UUID, _ id: UUID) -> String { "pinfolder:\(space.uuidString):\(id.uuidString)" }
    static func pinFoldersOrder(_ space: UUID) -> String { "pinfolders:" + space.uuidString }

    /// Each space's pin folders as items, whether or not this Mac draws
    /// them: with Folders in pinned rows off they wait for the switch.
    static func pinFolders(_ bySpace: [UUID: [PinFolder]]) -> [String: String] {
        var out: [String: String] = [:]
        for (space, folders) in bySpace where !folders.isEmpty {
            for folder in folders {
                let value = SyncedPinFolder(name: folder.name, parent: folder.parent, feed: folder.feed, color: folder.color)
                out[pinFolderKey(space, folder.id)] = SyncMerge.text(value)
            }
            out[pinFoldersOrder(space)] = SyncMerge.text(folders.map(\.id.uuidString))
        }
        return out
    }

    /// A space's pin folders as the merged items say, in the merged order:
    /// each folded or open as it is on this Mac, and a live folder's posts
    /// kept while its feed is the same. A folder deleted elsewhere goes;
    /// what it held is then at the top of the rows until its own items say
    /// where it went.
    static func applyPinFolders(_ live: [String: String], space: UUID, local: [PinFolder]) -> [PinFolder] {
        let prefix = "pinfolder:\(space.uuidString):"
        var found: [String: SyncedPinFolder] = [:]
        for (key, text) in live where key.hasPrefix(prefix) {
            let id = String(key.dropFirst(prefix.count))
            guard UUID(uuidString: id) != nil, let folder = SyncMerge.value(SyncedPinFolder.self, text) else { continue }
            found[id] = folder
        }
        return buildPinFolders(found, live: live, space: space, local: local)
    }

    static func applyPinFolders(_ live: [String: String], spaces: [UUID], localBySpace: [UUID: [PinFolder]]) -> [UUID: [PinFolder]] {
        var foundBySpace: [String: [String: SyncedPinFolder]] = [:]
        for (key, text) in live where key.hasPrefix("pinfolder:") {
            let rest = key.dropFirst(10)
            guard let colon = rest.firstIndex(of: ":") else { continue }
            let spaceKey = String(rest[..<colon])
            let id = String(rest[rest.index(after: colon)...])
            guard UUID(uuidString: id) != nil, let folder = SyncMerge.value(SyncedPinFolder.self, text) else { continue }
            foundBySpace[spaceKey, default: [:]][id] = folder
        }
        var out: [UUID: [PinFolder]] = [:]
        out.reserveCapacity(spaces.count)
        for space in spaces {
            let found = foundBySpace[space.uuidString] ?? [:]
            if found.isEmpty {
                out[space] = []
            } else {
                out[space] = buildPinFolders(found, live: live, space: space, local: localBySpace[space] ?? [])
            }
        }
        return out
    }

    private static func buildPinFolders(_ found: [String: SyncedPinFolder], live: [String: String],
                                        space: UUID, local: [PinFolder]) -> [PinFolder] {
        var localByID: [UUID: PinFolder] = [:]
        localByID.reserveCapacity(local.count)
        for folder in local where localByID[folder.id] == nil { localByID[folder.id] = folder }
        let order = live[pinFoldersOrder(space)].flatMap { SyncMerge.value([String].self, $0) } ?? []
        return SyncMerge.ordered(Set(found.keys), order: order, fallback: local.map(\.id.uuidString)).compactMap { text in
            guard let id = UUID(uuidString: text), let synced = found[text] else { return nil }
            let mine = local.first { $0.id == id }
            var folder = PinFolder(id: id, name: synced.name, parent: synced.parent, collapsed: mine?.collapsed ?? false,
                                   feed: synced.feed, color: synced.color)
            // Where it stands among its pins isn't synced: kept from here
            // while it is in the same folder, or each pass would send it
            // back above them.
            if let mine, mine.parent == synced.parent { folder.afterPin = mine.afterPin }
            folder.items = synced.feed != nil && mine?.feed == synced.feed ? mine?.items : nil
            return folder
        }
    }

    // MARK: bookmarks

    static let rootFolder = "root"

    static func bookmarkKey(_ id: UUID) -> String { "bm:" + id.uuidString }
    static func childrenKey(_ folder: String) -> String { "kids:" + folder }

    /// A bookmarks tree as items: each bookmark and folder, and each
    /// folder's list of what it holds, the top level under "root".
    static func bookmarks(_ roots: [Bookmark]) -> [String: String] {
        var out: [String: String] = [:]
        func walk(_ nodes: [Bookmark], in folder: String) {
            if !nodes.isEmpty { out[childrenKey(folder)] = SyncMerge.text(nodes.map(\.id.uuidString)) }
            for node in nodes {
                out[bookmarkKey(node.id)] = SyncMerge.text(SyncedBookmark(title: node.title, url: node.url))
                if node.isFolder { walk(node.children ?? [], in: node.id.uuidString) }
            }
        }
        walk(roots, in: rootFolder)
        return out
    }

    /// The tree the merged items say there is. A bookmark no folder lists
    /// any more — its folder deleted on one Mac while it was added there on
    /// another, or two folders moved into each other — goes at the end of
    /// the top level rather than being lost.
    static func applyBookmarks(_ live: [String: String]) -> [Bookmark] {
        var nodes: [String: SyncedBookmark] = [:]
        for (key, text) in live where key.hasPrefix("bm:") {
            let id = String(key.dropFirst(3))
            guard UUID(uuidString: id) != nil, let node = SyncMerge.value(SyncedBookmark.self, text) else { continue }
            nodes[id] = node
        }
        func kids(_ folder: String) -> [String] {
            live[childrenKey(folder)].flatMap { SyncMerge.value([String].self, $0) } ?? []
        }
        var placed = Set<String>()
        func build(_ folder: String) -> [Bookmark] {
            kids(folder).compactMap { id -> Bookmark? in
                guard let node = nodes[id], !placed.contains(id), let uuid = UUID(uuidString: id) else { return nil }
                placed.insert(id)
                let children = node.url == nil ? build(id) : nil
                return Bookmark(id: uuid, title: node.title, url: node.url, children: children)
            }
        }
        var roots = build(rootFolder)
        // What no folder reached: each, with what it holds, at the end.
        for id in nodes.keys.sorted() where !placed.contains(id) {
            guard let node = nodes[id], let uuid = UUID(uuidString: id) else { continue }
            placed.insert(id)
            roots.append(Bookmark(id: uuid, title: node.title, url: node.url, children: node.url == nil ? build(id) : nil))
        }
        return roots
    }

    /// Whether this build can read an item: only those can be found missing
    /// here and so deleted everywhere.
    static func understood(_ key: String, _ text: String) -> Bool {
        if key.hasPrefix("space:") { return SyncMerge.value(SyncedSpace.self, text) != nil }
        if key.hasPrefix("gradient:") { return SyncMerge.value(SpaceGradient.self, text)?.usable == true }
        if key.hasPrefix("strength:") { return strength(text) != nil }
        if key.hasPrefix("pin:") { return SyncMerge.value(SyncedPin.self, text) != nil }
        if key.hasPrefix("bm:") { return SyncMerge.value(SyncedBookmark.self, text) != nil }
        if key.hasPrefix("order:") || key.hasPrefix("kids:") { return SyncMerge.value([String].self, text) != nil }
        if key.hasPrefix("title:pin:") { return SyncMerge.value(String.self, text) != nil }
        if key.hasPrefix("pinfolder:") { return SyncMerge.value(SyncedPinFolder.self, text) != nil }
        if key.hasPrefix("pinfolders:") { return SyncMerge.value([String].self, text) != nil }
        if key.hasPrefix("infolder:") {
            return SyncMerge.value(String.self, text).flatMap(UUID.init(uuidString:)) != nil
        }
        if key.hasPrefix("set:") { return SyncSettings.known.contains(String(key.dropFirst(4))) }
        return false
    }
}
