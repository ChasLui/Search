import AppKit
import CloudKit
import Combine
import CryptoKit
import IOKit

// Sync with iCloud: the same open tabs, pins, spaces, bookmarks and a few
// settings on this Mac, Search on the iPhone, and other Macs, through the
// person's own iCloud. On for a new install once the welcome is left, off
// for anyone who had Search before until they turn it on (SyncDefault.swift;
// Settings › General › Sync with iCloud, or the What's New card). The rules
// are SYNC.md, here and in the Search-iOS repository, followed to the
// letter: change it there and here, or not at all.
//
//   - CloudKit container iCloud.com.officecommun.search, the private
//     database, one zone "Search", one record type "Item". CKSyncEngine.
//   - A record's name says what it holds: device.<uuid> (one device's open
//     tabs), pins.<space>, pinfolders.<space> (the folders a space's pinned
//     rows are in, see PinFolders.swift), spaces, bookmarks, settings. A
//     record name a build doesn't know is kept and never applied, so a
//     Search from before pinfolders (1.0.16 and older) and the iPhone pass
//     it over and leave it be. Its JSON goes in
//     encryptedValues["data"]; "at" is when the device that wrote it changed
//     it. No other field, ever.
//   - The latest write wins, record by record. Joining merges: the first
//     fetch comes before anything goes up, pins and bookmarks here are added
//     to iCloud's, and iCloud's settings win. Nothing is sent that is the
//     same JSON as the last one written or read (no echo).
//   - A record is written again over the last version read: this Mac's own
//     fields as it has them, anyone else's riding along untouched.
//   - Search's zone deleted (Delete Search's data from iCloud, anywhere):
//     sync turns off here and says why; nothing is put back.
//
// Only the Personal profile syncs: its spaces, each space's own pins, its
// bookmarks; the pins every space shows (Settings › Spaces & Pins) stay on
// this Mac. Open tabs go up as one list, every window's of every space,
// never a private tab, never a pinned one (pins travel as pins). History,
// passwords, cookies and site data never sync.
//
// The folder sync (Sync.swift, "Sync Macs through a folder") is the other way
// to do part of this, and both can be on: such a Mac is the
// bridge between Macs on another iCloud account, through the folder, and
// the iPhone and the Macs on its own iCloud. Each takes the other's changes
// as this Mac's own and passes them on. They can't take turns undoing each
// other: both compare values, send only what differs from what they last
// agreed, and stamp a change with when it happened here, so once this Mac
// has a value both settle on it. Open tabs stay with iCloud: the folder
// never carried them.
//
// CloudKit needs the iCloud entitlements, which need a provisioning profile
// that carries the container. build.sh signs with them only when the
// profile does; a build without them says so in Settings and never touches
// CloudKit (creating a CKContainer there would end the app). Test runs
// (SEARCH_PROBE) never do either.

// MARK: - the shapes SYNC.md adds to the Mac's own (PinDef, Bookmark, Space)

/// One device's open tabs, as the other devices see them.
struct DeviceTabs: Codable, Equatable {
    struct Page: Codable, Equatable, Hashable {
        var url: String
        var title: String
        /// The tab group it is in on that device (idea 1093), one of
        /// `groups`. Absent for a tab in none, and from a device that has
        /// no groups or a Search from before them, which reads it as none.
        var group: UUID? = nil
    }

    /// A tab group on that device: its tabs are the pages that name it, in
    /// the order `tabs` has them.
    struct Group: Codable, Equatable, Hashable {
        var id: UUID
        var name: String
        /// Its colour's number, as the Mac's TabGroup keeps it; absent: none.
        var colour: Int? = nil
        var collapsed: Bool? = nil
    }

    var name: String
    /// "ios" or "macos".
    var platform: String
    var at: Date
    var tabs: [Page]
    /// Absent while no tab is in a group (or groups are off there), so a
    /// device without them writes the same JSON it always has.
    var groups: [Group]? = nil

    /// The pages by group, in the groups' order, then those in none; a
    /// page naming a group the list doesn't have is in none.
    var sections: [(group: Group?, pages: [Page])] {
        let known = groups ?? []
        if known.isEmpty {
            return tabs.isEmpty ? [] : [(group: nil, pages: tabs)]
        }
        let ids = Set(known.map(\.id))
        var byGroup: [UUID: [Page]] = [:]
        var loose: [Page] = []
        for page in tabs {
            if let gid = page.group, ids.contains(gid) {
                byGroup[gid, default: []].append(page)
            } else {
                loose.append(page)
            }
        }
        var out: [(group: Group?, pages: [Page])] = []
        out.reserveCapacity(known.count + 1)
        for group in known {
            if let pages = byGroup[group.id], !pages.isEmpty {
                out.append((group: group, pages: pages))
            }
        }
        if !loose.isEmpty { out.append((group: nil, pages: loose)) }
        return out
    }
}

/// The settings every device shares, and only these.
struct SharedSettings: Codable, Equatable {
    /// Engine's raw value.
    var engine: String?
    /// The custom engine's template.
    var custom: String?
    /// The custom engine's suggestions address: https, with %s where the
    /// words go. Nil or empty, and it has none, as before.
    var suggest: String? = nil
    /// Look's raw value.
    var look: String?
}

// MARK: - what is kept between launches

/// What sync remembers: when each record last changed, its last JSON (in
/// this app's canonical encoding), the server's fields for each record, and
/// the engine's place. Pure: the rules live here and are tested here.
struct ICloudLedger: Codable, Equatable, Sendable {
    var device = UUID().uuidString
    /// The first full fetch is done: from then on, what changes here goes up.
    var joined = false
    var at: [String: Date] = [:]
    var values: [String: Data] = [:]
    /// Each record's system fields, archived (CKRecord.encodeSystemFields),
    /// so a save isn't taken for a stranger's.
    var fields: [String: Data] = [:]
    /// CKSyncEngine.State.Serialization, encoded.
    var state: Data?
    /// Kept by a build that applies pinfolders records. A ledger kept by
    /// one from before (1.0.16) may hold such records, read and set aside:
    /// they are merged in once, before anything goes up (ICloudSync.catchUp).
    /// Optional, so a ledger without it still reads, and an older build
    /// reading this one passes it over.
    var folders: Bool?
    /// Which Mac kept this ledger: ThisMac.fingerprint, a hash, never the
    /// hardware UUID itself, and never sent anywhere. Optional, so a ledger
    /// from before it still reads.
    var mac: String?

    var deviceKey: String { "device." + device }

    /// This ledger, as `mac`'s own. One that came from another Mac
    /// (Migration Assistant, a backup restored on a new Mac) carries that
    /// Mac's device id, and the two would take each other's tabs for their
    /// own and never see each other: it starts again as a new device,
    /// joining, as turning sync on does. What is on this Mac stays; the
    /// other Mac's record in iCloud is left alone. A ledger from before the
    /// fingerprint is taken as this Mac's.
    func claimed(by mac: String?) -> ICloudLedger {
        guard let mac, self.mac != mac else { return self }
        if self.mac == nil {
            var mine = self
            mine.mac = mac
            return mine
        }
        return ICloudLedger(folders: true, mac: mac)
    }

    /// Something here, offered: true when it differs from the last JSON
    /// written or read, and is now stamped and due to go up. Nothing before
    /// the first fetch.
    mutating func offer(_ key: String, _ data: Data, now: Date) -> Bool {
        guard joined, values[key] != data else { return false }
        values[key] = data
        at[key] = now
        return true
    }

    enum Arrival: Equatable {
        /// Ours is newer: ignored, and ours goes up again.
        case stale
        /// Taken: kept, and applied here.
        case taken
    }

    /// A record from iCloud. `canonical` is its JSON as this app writes it.
    mutating func arrive(_ key: String, canonical: Data, at stamp: Date) -> Arrival {
        if let ours = at[key], ours > stamp, values[key] != nil { return .stale }
        values[key] = canonical
        at[key] = stamp
        return .taken
    }

    /// A save refused because the server has another version: true when
    /// ours is the newer one and goes up again over it.
    func oursWins(_ key: String, serverAt: Date) -> Bool {
        guard let ours = at[key], values[key] != nil else { return false }
        return ours > serverAt
    }

    mutating func removed(_ key: String) {
        values[key] = nil
        at[key] = nil
        fields[key] = nil
    }

    /// Everything forgotten but which device this is.
    func fresh() -> ICloudLedger { ICloudLedger(device: device, folders: true, mac: mac) }
}

/// Something that tells this Mac from one set up from it with Migration
/// Assistant, which copies Search's files and settings: a hash of the
/// hardware UUID, salted, cut short. Kept only beside the sync ids, on this
/// Mac; nil where IOKit says nothing.
enum ThisMac {
    nonisolated static let fingerprint: String? = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let uuid = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String, !uuid.isEmpty else { return nil }
        return hash(uuid)
    }()

    nonisolated static func hash(_ uuid: String) -> String {
        SHA256.hash(data: Data(("search.sync.mac:" + uuid).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - the rules, worked out

enum ICloudMerge {
    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static func threadEncoder() -> JSONEncoder {
        let dict = Thread.current.threadDictionary
        let key = "search.icloud.encoder"
        if let existing = dict[key] as? JSONEncoder { return existing }
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        dict[key] = enc
        return enc
    }

    private static func threadDecoder() -> JSONDecoder {
        let dict = Thread.current.threadDictionary
        let key = "search.icloud.decoder"
        if let existing = dict[key] as? JSONDecoder { return existing }
        let dec = JSONDecoder()
        dict[key] = dec
        return dec
    }

    static func encode<T: Encodable>(_ value: T) -> Data? { try? threadEncoder().encode(value) }

    /// What a record holds, for passing through what this Mac doesn't know.
    enum Shape {
        case device, pins, folders, bookmarks, spaces, settings
    }

    /// The fields each shape's Mac type writes: its own, which it sets or
    /// clears. Any other field in a record is someone else's and rides
    /// along untouched (SYNC.md, "Fields a device doesn't know ride along").
    /// ICloudSyncTests checks these against the types themselves.
    static let known: [Shape: Set<String>] = [
        .pins: ["id", "letter", "home", "title", "name", "listed", "folder", "pair"],
        .folders: ["id", "name", "parent", "feed"],
        .bookmarks: ["id", "title", "url", "children"],
        .spaces: ["id", "name", "colour", "icon", "sharesSignIns", "downloads", "profile", "gradient", "strength"],
        .settings: ["engine", "custom", "suggest", "look"],
    ]

    /// JSON as both apps compare it: sorted keys, by one writer, so what was
    /// read and what goes up are alike byte for byte when they say the same.
    static func canonical(_ data: Data) -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return nil }
        return try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }

    static func hasForeignKeys(_ object: Any, shape: Shape) -> Bool {
        guard let keys = known[shape] else { return false }
        switch shape {
        case .settings:
            guard let dict = object as? [String: Any] else { return false }
            return dict.keys.contains { !keys.contains($0) }
        case .pins, .folders, .spaces, .bookmarks:
            func walk(_ list: [[String: Any]]) -> Bool {
                for node in list {
                    for key in node.keys where !keys.contains(key) { return true }
                    if shape == .bookmarks, let children = node["children"] as? [[String: Any]], walk(children) {
                        return true
                    }
                }
                return false
            }
            return walk(object as? [[String: Any]] ?? [])
        case .device:
            return false
        }
    }

    static func outgoing<T: Encodable>(_ value: T, over last: Data?, shape: Shape) -> Data? {
        guard let data = encode(value) else { return nil }
        if shape == .device { return data }
        guard let keys = known[shape] else { return canonical(data) }
        guard let last else {
            return shape == .spaces ? canonical(data) : data
        }
        if last == data {
            return shape == .spaces ? canonical(data) : data
        }
        guard let before = try? JSONSerialization.jsonObject(with: last) else {
            return shape == .spaces ? canonical(data) : data
        }
        if !hasForeignKeys(before, shape: shape) {
            return shape == .spaces ? canonical(data) : data
        }
        guard let mine = try? JSONSerialization.jsonObject(with: data) else {
            return canonical(data)
        }

        func keep(_ mine: [String: Any], _ before: [String: Any]?) -> [String: Any] {
            var out = mine
            for (key, value) in before ?? [:] where !keys.contains(key) { out[key] = value }
            return out
        }
        func byID(_ list: Any?) -> [String: [String: Any]] {
            var out: [String: [String: Any]] = [:]
            func walk(_ nodes: [[String: Any]]) {
                for node in nodes {
                    if let id = node["id"] as? String { out[id] = node }
                    if shape == .bookmarks, let children = node["children"] as? [[String: Any]] { walk(children) }
                }
            }
            walk(list as? [[String: Any]] ?? [])
            return out
        }
        let merged: Any
        switch shape {
        case .settings:
            merged = keep(mine as? [String: Any] ?? [:], before as? [String: Any])
        case .pins, .folders, .spaces, .bookmarks:
            let old = byID(before)
            func each(_ nodes: [[String: Any]]) -> [[String: Any]] {
                nodes.map { node in
                    var out = keep(node, (node["id"] as? String).flatMap { old[$0] })
                    if shape == .bookmarks, let children = node["children"] as? [[String: Any]] { out["children"] = each(children) }
                    return out
                }
            }
            merged = each(mine as? [[String: Any]] ?? [])
        case .device:
            merged = mine
        }
        guard let out = try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return canonical(data) }
        return out
    }

    static let decoder = JSONDecoder()

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) -> T? { try? threadDecoder().decode(type, from: data) }

    // MARK: bookmarks in parts (idea 1423)

    /// What one record's data may hold before the bookmarks go in several:
    /// CloudKit refuses a record over about 1 MB (a Zen import of some
    /// thousand pages was past it, and nothing of it ever went up).
    static let recordBudget = 700_000

    /// The record of a part of the bookmarks: `bookmarks` is the first, as
    /// ever; the rest are `bookmarks.2`, `bookmarks.3`… (SYNC.md).
    static func bookmarksKey(_ part: Int) -> String { part <= 1 ? "bookmarks" : "bookmarks.\(part)" }

    /// Which part a record name is, or nil when it isn't one.
    static func bookmarksPart(_ key: String) -> Int? {
        if key == "bookmarks" { return 1 }
        guard key.hasPrefix("bookmarks."), let part = Int(key.dropFirst("bookmarks.".count)), part >= 2 else { return nil }
        return part
    }

    /// The bookmark parts kept, in order.
    static func bookmarksParts(in values: [String: Data]) -> [(key: String, data: Data)] {
        values.compactMap { key, data in bookmarksPart(key).map { ($0, key, data) } }
            .sorted { $0.0 < $1.0 }.map { ($0.1, $0.2) }
    }

    private static func dump(_ object: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private final class FolderBox {
        let id: String?
        var shell: [String: Any]
        var children: [Any] = []
        init(shell: [String: Any]) {
            self.id = shell["id"] as? String
            self.shell = shell
        }
        func toDict() -> [String: Any] {
            var out = shell
            out["children"] = children.map { item -> Any in
                if let box = item as? FolderBox { return box.toDict() }
                return item
            }
            return out
        }
    }

    private static func jsonStringSize(_ s: String) -> Int {
        var total = 2
        for b in s.utf8 {
            if b == 0x22 || b == 0x5C || b == 0x0A || b == 0x0D || b == 0x09 || b == 0x08 || b == 0x0C {
                total += 2
            } else if b < 0x20 {
                total += 6
            } else {
                total += 1
            }
        }
        return total
    }

    private static func jsonSize(_ value: Any) -> Int {
        if let s = value as? String { return jsonStringSize(s) }
        if value is NSNull { return 4 }
        if let dict = value as? [String: Any] {
            var total = 2
            var first = true
            for (k, v) in dict {
                if !first { total += 1 }
                first = false
                total += jsonStringSize(k) + 1 + jsonSize(v)
            }
            return total
        }
        if let arr = value as? [Any] {
            var total = 2
            for (i, item) in arr.enumerated() {
                if i > 0 { total += 1 }
                total += jsonSize(item)
            }
            return total
        }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? 4 : 5
            }
            return num.stringValue.utf8.count
        }
        return dump(value)?.count ?? 0
    }

    static func splitBookmarks(_ whole: Data, budget: Int = recordBudget) -> [Data] {
        guard whole.count > budget, let list = try? JSONSerialization.jsonObject(with: whole) as? [[String: Any]] else { return [whole] }
        var parts: [[Any]] = [[]]
        var used = 0
        func open(_ path: [(id: String?, shell: [String: Any], overhead: Int)]) -> Int {
            var level = parts[parts.count - 1]
            var depth = 0
            for step in path {
                guard let last = level.last as? FolderBox, last.id == step.id else { break }
                level = last.children
                depth += 1
            }
            return depth
        }
        func insert(_ leaf: [String: Any], _ path: [(id: String?, shell: [String: Any], overhead: Int)]) {
            guard let first = path.first else {
                parts[parts.count - 1].append(leaf)
                return
            }
            let rootBox: FolderBox
            if let existing = parts[parts.count - 1].last as? FolderBox, existing.id == first.id {
                rootBox = existing
            } else {
                rootBox = FolderBox(shell: first.shell)
                parts[parts.count - 1].append(rootBox)
            }
            var current = rootBox
            for idx in 1..<path.count {
                let step = path[idx]
                if let existing = current.children.last as? FolderBox, existing.id == step.id {
                    current = existing
                } else {
                    let made = FolderBox(shell: step.shell)
                    current.children.append(made)
                    current = made
                }
            }
            current.children.append(leaf)
        }
        func place(_ leaf: [String: Any], through path: [(id: String?, shell: [String: Any], overhead: Int)]) {
            let leafCost = jsonSize(leaf) + 1
            let openDepth = open(path)
            var shellCost = 0
            for idx in openDepth..<path.count { shellCost += path[idx].overhead }
            var cost = leafCost + shellCost
            if used + cost > budget, used > 0 {
                parts.append([])
                used = 0
                var fullShellCost = 0
                for step in path { fullShellCost += step.overhead }
                cost = leafCost + fullShellCost
            }
            insert(leaf, path)
            used += cost
        }
        func walk(_ nodes: [[String: Any]], through path: [(id: String?, shell: [String: Any], overhead: Int)]) {
            for node in nodes {
                if let kids = node["children"] as? [[String: Any]], !kids.isEmpty {
                    var shell = node
                    shell["children"] = nil
                    let overhead = jsonSize(shell) + 16
                    walk(kids, through: path + [(shell["id"] as? String, shell, overhead)])
                } else {
                    place(node, through: path)
                }
            }
        }
        walk(list, through: [])
        let out: [Data] = parts.compactMap { part in
            let materialized: [[String: Any]] = part.compactMap { item in
                if let box = item as? FolderBox { return box.toDict() }
                return item as? [String: Any]
            }
            return dump(materialized)
        }
        return out.count == parts.count ? out : [whole]
    }

    static func joinBookmarks(_ parts: [Data]) -> Data? {
        guard parts.count > 1 else { return parts.first }
        func merge(_ into: inout [[String: Any]], _ more: [[String: Any]]) {
            var folderIndex: [String: Int] = [:]
            for (idx, existing) in into.enumerated() {
                if let id = existing["id"] as? String, existing["children"] != nil {
                    folderIndex[id] = idx
                }
            }
            for node in more {
                if let id = node["id"] as? String, let kids = node["children"] as? [[String: Any]],
                   let at = folderIndex[id] {
                    var host = into[at]
                    var have = host["children"] as? [[String: Any]] ?? []
                    host["children"] = nil
                    into[at]["children"] = nil
                    merge(&have, kids)
                    host["children"] = have
                    into[at] = host
                } else {
                    if let id = node["id"] as? String, node["children"] != nil {
                        folderIndex[id] = into.count
                    }
                    into.append(node)
                }
            }
        }
        var whole: [[String: Any]] = []
        for part in parts {
            guard let list = try? JSONSerialization.jsonObject(with: part) as? [[String: Any]] else { return nil }
            merge(&whole, list)
        }
        return dump(whole)
    }


    /// The tabs that go up: ordinary web pages, no pin, never a private tab,
    /// each address once.
    static func pages(_ tabs: [(url: URL?, title: String, shy: Bool, pinned: Bool)]) -> [DeviceTabs.Page] {
        pages(tabs.map { (url: $0.url, title: $0.title, shy: $0.shy, pinned: $0.pinned, group: nil) })
    }

    /// The same, each with the group it is in (idea 1093).
    static func pages(_ tabs: [(url: URL?, title: String, shy: Bool, pinned: Bool, group: UUID?)]) -> [DeviceTabs.Page] {
        var seen = Set<String>()
        return tabs.compactMap { tab in
            guard !tab.shy, !tab.pinned, let url = tab.url,
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  seen.insert(url.absoluteString).inserted
            else { return nil }
            return DeviceTabs.Page(url: url.absoluteString, title: tab.title, group: tab.group)
        }
    }

    /// The groups that go up with the pages: those a page that goes up is
    /// in, in the order the pages first name them, each once. Nil when
    /// there is none, so the record is the same JSON as before groups.
    static func groups(_ all: [TabGroup], for pages: [DeviceTabs.Page]) -> [DeviceTabs.Group]? {
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var seen = Set<UUID>()
        let out = pages.compactMap(\.group).compactMap { id -> DeviceTabs.Group? in
            guard seen.insert(id).inserted, let group = byID[id] else { return nil }
            return DeviceTabs.Group(id: group.id, name: group.name, colour: group.colour,
                                    collapsed: group.collapsed ? true : nil)
        }
        return out.isEmpty ? nil : out
    }

    /// Joining: iCloud's pins, then each of ours not already there by id or
    /// by address.
    /// A pin both have keeps the folder and the row it has here where
    /// iCloud's says none (idea 1608): a copy written by a device that
    /// doesn't know them, or one that had them flat, never takes a pin out
    /// of its folder on a Mac joining.
    static func union(pins theirs: [PinDef], _ ours: [PinDef]) -> [PinDef] {
        var oursByID: [UUID: PinDef] = [:]
        var oursByHome: [String: PinDef] = [:]
        oursByID.reserveCapacity(ours.count)
        oursByHome.reserveCapacity(ours.count)
        for def in ours {
            if oursByID[def.id] == nil { oursByID[def.id] = def }
            if oursByHome[def.home] == nil { oursByHome[def.home] = def }
        }
        var theirIDs = Set<UUID>()
        var theirHomes = Set<String>()
        theirIDs.reserveCapacity(theirs.count)
        theirHomes.reserveCapacity(theirs.count)
        let kept = theirs.map { def -> PinDef in
            theirIDs.insert(def.id)
            theirHomes.insert(def.home)
            guard def.folder == nil || def.listed == nil,
                  let mine = oursByID[def.id] ?? oursByHome[def.home]
            else { return def }
            var def = def
            if def.listed == nil, mine.listed == true { def.listed = true }
            if def.folder == nil, def.listed == true, let folder = mine.folder { def.folder = folder }
            return def
        }
        return kept + ours.filter { !theirIDs.contains($0.id) && !theirHomes.contains($0.home) }
    }

    /// Joining: iCloud's bookmarks, then ours that aren't there by id or by
    /// address. A folder of ours that isn't there comes with only what in
    /// it isn't there either, and not at all once that is nothing.
    static func union(bookmarks theirs: [Bookmark], _ ours: [Bookmark]) -> [Bookmark] {
        func flat(_ nodes: [Bookmark]) -> [Bookmark] { nodes.flatMap { [$0] + flat($0.children ?? []) } }
        let known = flat(theirs)
        let ids = Set(known.map(\.id))
        let urls = Set(known.compactMap(\.url))
        func missing(_ nodes: [Bookmark]) -> [Bookmark] {
            nodes.compactMap { node in
                guard !ids.contains(node.id) else { return nil }
                if let url = node.url { return urls.contains(url) ? nil : node }
                var folder = node
                folder.children = missing(node.children ?? [])
                return (folder.children ?? []).isEmpty && !(node.children ?? []).isEmpty ? nil : folder
            }
        }
        return theirs + missing(ours)
    }

    /// Joining: iCloud's spaces, then ours it doesn't have.
    /// Whether a spaces list takes away two or more of the spaces here
    /// (the first never counts: it is never taken away).
    static func dropsSeveral(theirs: [Space], before: [Space]) -> Bool {
        let kept = Set(theirs.map(\.id))
        return before.filter { !$0.isFirst && !kept.contains($0.id) }.count >= 2
    }

    static func union(spaces theirs: [Space], _ ours: [Space]) -> [Space] {
        let theirIDs = Set(theirs.map(\.id))
        return theirs + ours.filter { !theirIDs.contains($0.id) }
    }

    // MARK: pin folders

    /// The record of a space's pin folders: pinfolders.<space>.
    static func foldersKey(_ space: UUID) -> String { "pinfolders." + space.uuidString }

    /// A pin folder as it goes up: what it is and where, never how this
    /// Mac shows it. Whether it is folded stays on each Mac, as a tab
    /// group's does; a live folder's posts are fetched by each Mac itself
    /// (two Macs fetching a minute apart would otherwise take turns
    /// writing them).
    struct CloudFolder: Codable, Equatable {
        var id: UUID
        var name: String
        var parent: UUID?
        var feed: URL?
    }

    static func forCloud(_ folder: PinFolder) -> CloudFolder {
        CloudFolder(id: folder.id, name: folder.name, parent: folder.parent, feed: folder.feed)
    }

    /// The folders iCloud has, made this Mac's: each one folded or not as
    /// it is here, and a live folder's posts kept while its feed is the
    /// same. `joining`: ours iCloud doesn't have yet come after, so a Mac
    /// joining loses none of its own.
    /// Whether another device's folders list takes every one of a space's
    /// folders here, or two or more at once (idea 1608): far likelier a
    /// Mac whose own list didn't read or hadn't come yet than folders
    /// deleted one after another elsewhere. Taken, the pins here would be
    /// left flat. Refused as an empty pins list is (#1764): ours stay and
    /// go back up. One folder deleted elsewhere still carries.
    static func dropsFolders(theirs: [PinFolder], mine: [PinFolder]) -> Bool {
        let kept = Set(theirs.map(\.id))
        let gone = mine.filter { !kept.contains($0.id) }.count
        return gone > 0 && (theirs.isEmpty || gone >= 2)
    }

    /// Whether pins that came are rows (idea 1457): on a Mac whose pinned
    /// rows were never switched either way, they show as rows, in their
    /// folders, as on the Mac that sent them, rather than as squares.
    static func bringsRows(_ defs: [PinDef]) -> Bool {
        defs.contains { $0.listed == true }
    }

    static func adopt(folders theirs: [PinFolder], local: [PinFolder], joining: Bool) -> [PinFolder] {
        var localByID: [UUID: PinFolder] = [:]
        localByID.reserveCapacity(local.count)
        for item in local where localByID[item.id] == nil { localByID[item.id] = item }
        var out = theirs.map { folder -> PinFolder in
            var folder = folder
            let mine = localByID[folder.id]
            folder.collapsed = mine?.collapsed ?? false
            folder.items = folder.feed != nil && mine?.feed == folder.feed ? mine?.items : nil
            return folder
        }
        if joining {
            let theirIDs = Set(theirs.map(\.id))
            out += local.filter { !theirIDs.contains($0.id) }
        }
        return out
    }

    static func forCloud(_ space: Space) -> Space {
        var space = space
        space.downloads = nil
        space.profile = nil
        return space
    }

    static func adopt(spaces theirs: [Space], local: [Space], home: UUID = Spaces.home(of: Profile.personalID)) -> [Space] {
        var localByID: [UUID: Space] = [:]
        localByID.reserveCapacity(local.count)
        for item in local where localByID[item.id] == nil { localByID[item.id] = item }
        var out = theirs.map { space -> Space in
            var space = forCloud(space)
            if let mine = localByID[space.id] {
                space.downloads = mine.downloads
                space.sharesSignIns = mine.sharesSignIns
            }
            return space
        }
        if !out.contains(where: \.isFirst), home == Space.firstID {
            out.insert(local.first(where: \.isFirst) ?? Space.first(), at: 0)
        }
        return out
    }

    static func carryRows(_ incoming: [PinDef], raw: Data, local: [PinDef]) -> [PinDef] {
        if incoming.contains(where: { $0.listed != nil || $0.folder != nil }) { return incoming }
        guard let list = try? JSONSerialization.jsonObject(with: raw) as? [[String: Any]],
              !list.contains(where: { $0["listed"] != nil || $0["folder"] != nil })
        else { return incoming }
        var localByID: [UUID: PinDef] = [:]
        localByID.reserveCapacity(local.count)
        for item in local where localByID[item.id] == nil { localByID[item.id] = item }
        return incoming.map { def in
            guard let mine = localByID[def.id] else { return def }
            var def = def
            def.listed = mine.listed
            def.folder = mine.folder
            return def
        }
    }

    /// The space this Mac takes as Personal's home, if any (idea 1457).
    /// With spaces off a Mac shows only its home, and each Mac keeps its
    /// own: a Mac whose import replaced the first space (Browser.takeArc)
    /// has an imported space for home, a new Mac the first space. Its pins
    /// and pin folders came, but under a space this Mac never shows. So a
    /// Mac still on the first space, with nothing of its own pinned there,
    /// takes the first space of iCloud's `spaces` (the one the iPhone
    /// shows, SYNC.md) when that one holds pins or folders here, and is
    /// signed in as the first space is (the same store: no page reopens
    /// signed out). `holds`: whether a space has pins or pin folders here.
    ///
    /// Not only iCloud's very first: the first in its order that holds
    /// something here (1457, reopened). After Search's data is deleted from
    /// iCloud and sync turned on again, the Mac that turns on first joins an
    /// empty iCloud and its own empty first space goes up as `spaces`; the
    /// Mac with the pins, joining after, adds its spaces behind that one. The
    /// top of `spaces` is then this Mac's own empty home, and nothing moved.
    /// A space with nothing pinned or foldered here is never what another
    /// Mac shows, so it is passed over, as is one with sign-ins of its own.
    static func home(here: UUID, cloud: [Space], local: [Space], holds: (UUID) -> Bool) -> UUID? {
        guard here == Space.firstID, !holds(here) else { return nil }
        return cloud.first { top in
            guard top.id != here, let mine = local.first(where: { $0.id == top.id }) else { return false }
            return mine.sharesSignIns == true && holds(top.id)
        }?.id
    }

    @MainActor static func settings(_ prefs: Preferences) -> SharedSettings {
        SharedSettings(engine: prefs.engine.rawValue, custom: prefs.customEngine,
                       suggest: prefs.customSuggest, look: prefs.look.rawValue)
    }

    /// iCloud's settings here: only the four, and only values this build
    /// knows.
    @MainActor static func apply(_ settings: SharedSettings, to prefs: Preferences) {
        if let raw = settings.engine, let engine = Engine(rawValue: raw), engine != prefs.engine { prefs.engine = engine }
        if let custom = settings.custom, custom != prefs.customEngine { prefs.customEngine = custom }
        if let suggest = settings.suggest, suggest != prefs.customSuggest { prefs.customSuggest = suggest }
        if let raw = settings.look, let look = Look(rawValue: raw), look != prefs.look { prefs.look = look }
    }
}

// MARK: - the two sides it stands between

/// CloudKit, or a stand-in for it in the tests.
@MainActor
protocol ICloudEngine: AnyObject {
    func save(_ keys: [String])
    func delete(_ keys: [String])
    /// Everything new in iCloud: arrives through ICloudSync.arrived.
    func fetch() async throws
    func send() async throws
    /// Search's zone, gone from iCloud for every device.
    func eraseZone() async throws
    func account() async -> ICloudSync.Account
    func close()
}

/// What sync reads and changes on this Mac, or a stand-in in the tests.
@MainActor
protocol ICloudLocal: AnyObject {
    var deviceName: String { get }
    func openTabs() -> [DeviceTabs.Page]
    /// The groups the open tabs are in (see ICloudMerge.groups).
    func openGroups(for pages: [DeviceTabs.Page]) -> [DeviceTabs.Group]?
    func spaces() -> [Space]
    /// `removing`: spaces here and not in `spaces` are deleted, as Delete
    /// Space does.
    func adopt(spaces: [Space], removing: Bool)
    func pins(_ space: UUID) -> [PinDef]
    func adopt(pins: [PinDef], space: UUID)
    /// A space's pin folders (PinFolders.swift), kept whether or not this
    /// Mac draws them: with Folders in pinned rows off they wait for the
    /// switch, as the folders this Mac made itself do.
    func pinFolders(_ space: UUID) -> [PinFolder]
    func adopt(pinFolders: [PinFolder], space: UUID)
    /// Pins came that are rows (ICloudMerge.bringsRows): pinned rows shown
    /// here, unless they were ever switched here, either way.
    func showRows()
    /// More than one space here, come from another Mac (idea 1457):
    /// spaces shown, unless they were ever switched here, either way.
    func showSpaces()
    func bookmarks() -> [Bookmark]
    func adopt(bookmarks: [Bookmark])
    func settings() -> SharedSettings
    func adopt(settings: SharedSettings)
    /// Whether spaces are on (Settings › Spaces): off, a window shows only
    /// Personal's home.
    var spacesOn: Bool { get }
    /// Personal's home: the space a window shows with spaces off.
    func home() -> UUID
    /// Personal's home moved to `space`, one this Mac has: the windows
    /// showing the old one go there with their open tabs, and the old one,
    /// left with nothing, goes, as an import leaves it (ICloudMerge.home).
    func take(home space: UUID)
}

extension ICloudLocal {
    /// None, for a stand-in that has no groups.
    func openGroups(for pages: [DeviceTabs.Page]) -> [DeviceTabs.Group]? { nil }
    func showRows() {}
    func showSpaces() {}
}

// MARK: - sync

@MainActor
final class ICloudSync: ObservableObject {
    static let shared = ICloudSync(
        local: MacSide(),
        defaults: Store.settings,
        file: Store.file("icloud.json"),
        // Never in a test run, and only in a build signed for it.
        available: !Store.testing && ICloudSync.entitled,
        makeEngine: { owner, state in CloudKitEngine(owner: owner, state: state) }
    )

    nonisolated static let containerID = "iCloud.com.officecommun.search"
    nonisolated static let zoneName = "Search"
    nonisolated static let recordType = "Item"
    nonisolated static let onKey = "icloud.sync"
    /// Why sync turned itself off, for the setting's line until it is
    /// turned on again.
    nonisolated static let offKey = "icloud.off"

    enum Account: Equatable {
        /// Not asked yet.
        case unknown
        case signedIn, signedOut, restricted
        /// Signed in to iCloud, with iCloud turned off for Search.
        case offForSearch
        /// CKAccountStatus.temporarilyUnavailable: the Apple Account wants
        /// something (terms, a password) before iCloud carries on.
        case needsAttention
        /// CKAccountStatus.couldNotDetermine, or asking failed: tried again
        /// later (`retryLater`).
        case unreachable
    }

    /// CloudKit's answer, as this Mac tells it. `signedInToICloud`: the
    /// Mac has an iCloud account at all (FileManager's ubiquity token), so
    /// "no account" for Search's container means iCloud is off for Search.
    nonisolated static func account(_ status: CKAccountStatus?, signedInToICloud: Bool) -> Account {
        guard let status else { return .unreachable }
        switch status {
        case .available: return .signedIn
        case .noAccount: return signedInToICloud ? .offForSearch : .signedOut
        case .restricted: return .restricted
        case .temporarilyUnavailable: return .needsAttention
        case .couldNotDetermine: return .unreachable
        @unknown default: return .unreachable
        }
    }

    /// Why it isn't syncing, under "Sync with iCloud" (idea 1330). None
    /// while signed in, or before iCloud has been asked.
    nonisolated static func line(_ account: Account) -> String? {
        switch account {
        case .signedIn, .unknown: return nil
        case .signedOut: return "Sign in to iCloud in System Settings"
        case .offForSearch: return "Turn on iCloud for Search in System Settings › Apple Account › iCloud"
        case .restricted: return "iCloud is restricted on this Mac"
        case .needsAttention: return "Your Apple Account needs attention in System Settings"
        case .unreachable: return "Couldn't reach iCloud. Trying again."
        }
    }

    /// The wait before the next try after iCloud couldn't be reached:
    /// 30 s, doubling, at most 15 min.
    nonisolated static func backoff(_ attempt: Int) -> TimeInterval {
        min(30 * pow(2, Double(min(attempt, 10))), 900)
    }

    /// Localized version of `line(_:)` for UI display.
    static func localizedLine(_ account: Account) -> String? {
        let language = Language.shared
        switch account {
        case .signedIn, .unknown: return nil
        case .signedOut: return language.text("icloud.account.signed_out", fallback: "Sign in to iCloud in System Settings")
        case .offForSearch: return language.text("icloud.account.off_for_search", fallback: "Turn on iCloud for Search in System Settings › Apple Account › iCloud")
        case .restricted: return language.text("icloud.summary.restricted", fallback: "iCloud is restricted on this Mac")
        case .needsAttention: return language.text("icloud.account.needs_attention", fallback: "Your Apple Account needs attention in System Settings")
        case .unreachable: return language.text("icloud.account.unreachable", fallback: "Couldn't reach iCloud. Trying again.")
        }
    }

    /// Localized version of `profileLine(several:name:elsewhere:)` for UI display.
    static func localizedProfileLine(several: Bool, name: String, elsewhere: Bool) -> String? {
        guard several else { return nil }
        return elsewhere
            ? Language.shared.format("icloud.profile.syncs_elsewhere", fallback: "Syncs the %1$@ profile · Switch to %1$@ to sync", name)
            : Language.shared.format("icloud.profile.syncs", fallback: "Syncs the %1$@ profile", name)
    }

    /// Translates canonical English `problem` strings for UI display while
    /// keeping `problem` / `line` / `say` / `upload` canonical for nonisolated callers and tests.
    private static func localizedProblem(_ text: String) -> String {
        let language = Language.shared
        for account in [Account.signedOut, .offForSearch, .restricted, .needsAttention, .unreachable] {
            if line(account) == text, let localized = localizedLine(account) { return localized }
        }
        switch text {
        case "Sign in to iCloud in System Settings to sync":
            return language.text("icloud.say.not_authenticated", fallback: text)
        case "Your iCloud is full":
            return language.text("icloud.say.quota", fallback: text)
        case "Too big for iCloud to take in one piece":
            return language.text("icloud.say.limit_exceeded", fallback: text)
        case "Offline. Sync carries on when you're back":
            return language.text("icloud.say.offline", fallback: text)
        default:
            let prefix = "Couldn\u{2019}t send "
            if text.hasPrefix(prefix), let colon = text.range(of: ": ") {
                let kindRaw = String(text[prefix.endIndex..<colon.lowerBound])
                let whyRaw = String(text[colon.upperBound...])
                let kind: String
                switch kindRaw {
                case "open tabs": kind = language.text("icloud.kind.open_tabs", fallback: kindRaw)
                case "pin folders": kind = language.text("icloud.kind.pin_folders", fallback: kindRaw)
                case "pins": kind = language.text("icloud.kind.pins", fallback: kindRaw)
                case "bookmarks": kind = language.text("icloud.kind.bookmarks", fallback: kindRaw)
                case "spaces": kind = language.text("icloud.kind.spaces", fallback: kindRaw)
                case "settings": kind = language.text("icloud.kind.settings", fallback: kindRaw)
                case "something": kind = language.text("icloud.kind.something", fallback: kindRaw)
                default: kind = kindRaw
                }
                let why: String
                switch whyRaw {
                case "sign in to iCloud in System Settings to sync":
                    why = language.text("icloud.say.not_authenticated", fallback: "Sign in to iCloud in System Settings to sync")
                case "your iCloud is full":
                    why = language.text("icloud.say.quota", fallback: "Your iCloud is full")
                case "too big for iCloud to take in one piece":
                    why = language.text("icloud.say.limit_exceeded", fallback: "Too big for iCloud to take in one piece")
                case "offline. Sync carries on when you're back":
                    why = language.text("icloud.say.offline", fallback: "Offline. Sync carries on when you're back")
                default: why = whyRaw
                }
                return language.format("icloud.upload.failed", fallback: "Couldn\u{2019}t send %1$@: %2$@", kind, why)
            }
            return text
        }
    }

    /// The line under the row about which profile goes to iCloud: only
    /// with more than one profile. `elsewhere`: the window in front is
    /// another profile's, whose tabs, pins and bookmarks don't sync.
    nonisolated static func profileLine(several: Bool, name: String, elsewhere: Bool) -> String? {
        guard several else { return nil }
        return elsewhere ? "Syncs the \(name) profile · Switch to \(name) to sync" : "Syncs the \(name) profile"
    }

    /// Turned on in Settings.
    @Published private(set) var on: Bool
    /// The other devices' open tabs, by device id.
    @Published private(set) var others: [String: DeviceTabs] = [:]
    @Published private(set) var lastSynced: Date?
    @Published private(set) var problem: String?
    @Published private(set) var account: Account = .unknown

    /// This build can: signed with the iCloud entitlements, not a test run.
    let available: Bool

    private(set) var ledger = ICloudLedger()
    private(set) var engine: ICloudEngine?
    private let local: ICloudLocal
    private let defaults: UserDefaults
    private let file: URL?
    private let makeEngine: (ICloudSync, Data?) -> ICloudEngine
    /// ThisMac.fingerprint, or a stand-in in the tests.
    private let mac: String?
    private var bag: Set<AnyCancellable> = []
    private var timer: Timer?
    private var pending: DispatchWorkItem?
    private var joining = false
    private var refreshing = false
    private var lastFetchAt: Date = .distantPast
    var activeRefreshInterval: TimeInterval = 30
    private var ticks = 0
    /// The next try after iCloud couldn't be reached, and how many came
    /// before it; one at a time.
    private var retry: DispatchWorkItem?
    private(set) var retries = 0
    /// The wait before that try, for the tests and the bench.
    private(set) var retryDelay: TimeInterval?
    /// Shrinks the waits in the tests.
    var retryScale: TimeInterval = 1

    init(local: ICloudLocal, defaults: UserDefaults, file: URL?, available: Bool,
         mac: String? = ThisMac.fingerprint,
         makeEngine: @escaping (ICloudSync, Data?) -> ICloudEngine) {
        self.local = local
        self.defaults = defaults
        self.file = file
        self.available = available
        self.mac = mac
        self.makeEngine = makeEngine
        ledger.mac = mac
        on = defaults.bool(forKey: ICloudSync.onKey)
    }

    /// Anything running, waiting or listening: nothing while it's off.
    var isScheduled: Bool { engine != nil || timer != nil || pending != nil || !bag.isEmpty }

    var joined: Bool { ledger.joined }

    // MARK: never from inside CloudKit's callbacks
    //
    // CloudKit stops the app ("Cannot await a call into CKSyncEngine from
    // within a delegate callback…") when a call that comes back to the
    // delegate is awaited inside one of its callbacks, and a plain Task
    // started from a callback counts as inside it: it inherits the
    // callback's context. Sign-in arrives as a callback, and joining
    // awaits a fetch. So all work that awaits the engine starts in a
    // detached task, and every awaited call into the engine is made from
    // one, whoever calls; what it changes here is changed on the main
    // actor, after.

    /// Work that awaits the engine, in a task of its own.
    private func detach(_ work: @escaping @MainActor (ICloudSync) async -> Void) {
        Task.detached { [weak self] in
            guard let self else { return }
            await work(self)
        }
    }

    /// One awaited call into the engine, in a task of its own.
    private static func outside<T>(_ call: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task.detached { try await call() }.value
    }

    /// The running process's own signature, as for passkeys
    /// (Preferences.entitledToPasskeys): the container, with CloudKit.
    nonisolated static var entitled: Bool {
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let containers = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-container-identifiers" as CFString, nil)
        let services = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
        return ((containers as? [String]) ?? []).contains(containerID)
            && ((services as? [String]) ?? []).contains("CloudKit")
    }

    // MARK: on and off

    /// At launch: carries on if it was on.
    func start() {
        guard on, available, engine == nil else { return }
        if let saved = load() {
            ledger = saved.claimed(by: mac)
            if ledger != saved { save() }
        } else {
            ledger = ledger.fresh()
        }
        begin()
    }

    /// The switch turned on: always as a device joining.
    func turnOn() {
        guard available, !on else { return }
        on = true
        defaults.set(true, forKey: ICloudSync.onKey)
        defaults.removeObject(forKey: ICloudSync.offKey)
        // A new id each time: turning off took the old one's record away,
        // and two Macs cloned before ICloudLedger.mac part this way.
        ledger = ICloudLedger(folders: true, mac: mac)
        save()
        begin()
    }

    /// On from the welcome or the What's New card. As `turnOn` where this
    /// build can reach iCloud; where it can't (a build not signed for it,
    /// a test run), the choice is kept and waits, with no engine and no
    /// error: Settings says why, as it does for the switch. A later build
    /// that can starts it at launch (`start`).
    func turnOnOrWait() {
        guard !on else { return }
        if available { turnOn(); return }
        on = true
        defaults.set(true, forKey: ICloudSync.onKey)
        defaults.removeObject(forKey: ICloudSync.offKey)
    }

    /// Off: this device's tabs leave the others; everything else stays, in
    /// iCloud and here.
    func turnOff() {
        guard on else { return }
        on = false
        defaults.removeObject(forKey: ICloudSync.onKey)
        let engine = self.engine
        stop()
        if let engine, ledger.joined {
            engine.delete([ledger.deviceKey])
            Task.detached { _ = try? await ICloudSync.outside { try await engine.send() }; await engine.close() }
        } else {
            engine?.close()
        }
        ledger = ledger.fresh()
        save()
        others = [:]
        lastSynced = nil
        problem = nil
    }

    /// Everything Search keeps in iCloud, gone, for every device; sync off
    /// here. What is on each device stays.
    func erase() {
        guard let engine else { return }
        stop()
        on = false
        defaults.removeObject(forKey: ICloudSync.onKey)
        detach { sync in
            do { try await ICloudSync.outside { try await engine.eraseZone() } } catch { sync.problem = ICloudSync.say(error) }
            engine.close()
        }
        ledger = ledger.fresh()
        save()
        others = [:]
        lastSynced = nil
    }

    private func begin() {
        engine = makeEngine(self, ledger.state)
        let poke: (Notification) -> Void = { [weak self] _ in self?.schedule() }
        for name in [Spaces.changed, Pins.changed, Bookmarks.saved] {
            NotificationCenter.default.publisher(for: name).sink(receiveValue: poke).store(in: &bag)
        }
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.account == .signedIn { self.refresh(minInterval: self.activeRefreshInterval) } else { self.recheck() }
            }.store(in: &bag)
        // Signed in, out, or iCloud turned on for Search in System Settings.
        NotificationCenter.default.publisher(for: .CKAccountChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.recheck() }.store(in: &bag)
        let prefs = Shared.prefs
        Publishers.Merge4(
            prefs.$engine.dropFirst().map { _ in () },
            prefs.$customEngine.dropFirst().map { _ in () },
            prefs.$customSuggest.dropFirst().map { _ in () },
            prefs.$look.dropFirst().map { _ in () }
        ).sink { [weak self] in self?.schedule() }.store(in: &bag)
        // Tabs open and close without telling anyone: looked at every half
        // minute, sent only when the list differs. iCloud asked again every
        // five.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.ticks += 1
                if self.ticks % 10 == 0 { self.refresh() } else { self.publish() }
            }
        }
        timer?.tolerance = 5 // Lets macOS batch this wakeup with others.
        // Joined before (a relaunch): what changed meanwhile, both ways.
        // Otherwise the first fetch, then the merge.
        detach { sync in
            if sync.ledger.joined {
                guard let engine = sync.engine else { return }
                let now = (try? await ICloudSync.outside { await engine.account() }) ?? .unreachable
                guard sync.engine === engine else { return }
                sync.noted(now)
                guard now == .signedIn else { return }
                sync.refresh()
                sync.publish()
            } else {
                await sync.join()
            }
        }
    }

    private func stop() {
        bag.removeAll()
        timer?.invalidate()
        timer = nil
        pending?.cancel()
        pending = nil
        engine = nil
        joining = false
        refreshing = false
        lastFetchAt = .distantPast
        retry?.cancel()
        retry = nil
        retries = 0
        retryDelay = nil
        cachedDeviceTabs = nil
        cachedSpaces = nil
        cachedPins.removeAll()
        cachedFolders.removeAll()
        cachedBookmarks = nil
        cachedSettings = nil
        noForeignFields.removeAll()
    }

    /// What iCloud said about the account: the line for it, and another
    /// try later when it couldn't be reached. Never a tight loop: one try
    /// waiting at a time, each wait longer than the last.
    func noted(_ now: Account) {
        account = now
        if now == .unreachable {
            problem = ICloudSync.line(now)
            retryLater()
            return
        }
        retry?.cancel()
        retry = nil
        retries = 0
        retryDelay = nil
        if let line = ICloudSync.line(now) {
            problem = line
        } else if let problem, ICloudSync.isAccountLine(problem) {
            self.problem = nil
        }
    }

    private static func isAccountLine(_ text: String) -> Bool {
        [Account.signedOut, .offForSearch, .restricted, .needsAttention, .unreachable].contains { line($0) == text }
    }

    private func retryLater() {
        guard engine != nil, retry == nil else { return }
        let delay = ICloudSync.backoff(retries)
        retries += 1
        retryDelay = delay
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retry = nil
                self.recheck()
            }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay * retryScale, execute: work)
    }

    /// iCloud asked again about the account: on CKAccountChanged, back in
    /// front while not signed in, and after a wait when it couldn't be
    /// reached. Joins when it can.
    func recheck() {
        guard let engine else { return }
        retry?.cancel()
        retry = nil
        guard ledger.joined else { detach { await $0.join() }; return }
        detach { sync in
            let now = (try? await ICloudSync.outside { await engine.account() }) ?? .unreachable
            guard sync.engine === engine else { return }
            sync.noted(now)
            if now == .signedIn { sync.refresh() }
        }
    }

    private func schedule(after delay: TimeInterval = 2) {
        guard engine != nil else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.pending = nil
                self?.publish()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func refresh(minInterval: TimeInterval = 0) {
        guard let engine else { return }
        guard ledger.joined else { detach { await $0.join() }; return }
        guard !refreshing else { return }
        if minInterval > 0, Date().timeIntervalSince(lastFetchAt) < minInterval { return }
        refreshing = true
        detach { sync in
            defer { sync.refreshing = false }
            do {
                try await ICloudSync.outside { try await engine.fetch() }
                sync.lastFetchAt = Date()
                sync.synced()
            } catch {
                sync.problem = ICloudSync.say(error)
            }
        }
    }

    func join() async {
        guard let engine, !ledger.joined, !joining else { return }
        joining = true
        defer { joining = false }
        retry?.cancel()
        retry = nil
        let now = (try? await ICloudSync.outside { await engine.account() }) ?? .unreachable
        guard self.engine === engine else { return }
        noted(now)
        guard now == .signedIn else { return }
        do {
            try await ICloudSync.outside { try await engine.fetch() }
        } catch {
            problem = ICloudSync.say(error)
            return
        }
        guard self.engine === engine else { return }
        lastFetchAt = Date()
        let keys = ledger.values.keys.sorted { order($0) < order($1) }
        var appliedBookmarks = false
        for key in keys {
            if ICloudMerge.bookmarksPart(key) != nil {
                guard !appliedBookmarks else { continue }
                appliedBookmarks = true
                apply("bookmarks", joining: true)
            } else {
                apply(key, joining: true)
            }
        }
        ledger.joined = true
        ledger.folders = true
        problem = nil
        synced()
        save()
        publish()
    }

    /// Spaces first, so pins have their space; then the folders, so pins
    /// land in theirs at once.
    private func order(_ key: String) -> Int {
        key == "spaces" ? 0 : key.hasPrefix("pinfolders.") ? 1 : key.hasPrefix("pins.") ? 2 : 3
    }

    /// A ledger kept by a Search from before pinfolders records (1.0.16):
    /// any it read then, set aside, merged in now as a Mac joining merges,
    /// before anything goes up, so neither this Mac's folders nor the
    /// other Macs' are written over. Once.
    func catchUp() {
        guard ledger.joined, ledger.folders != true else { return }
        let keys = ledger.values.keys.filter { $0.hasPrefix("pinfolders.") }.sorted()
        for key in keys { apply(key, joining: true) }
        ledger.folders = true
        save()
    }

    // MARK: what changes here

    private var cachedDeviceTabs: (data: Data, tabs: DeviceTabs)?
    private var cachedSpaces: (data: Data, value: [Space])?
    private var cachedPins: [UUID: (data: Data, value: [PinDef])] = [:]
    private var cachedFolders: [UUID: (data: Data, value: [PinFolder])] = [:]
    private var cachedBookmarks: (parts: [Data], value: [Bookmark])?
    private var cachedSettings: (data: Data, value: SharedSettings)?
    private var noForeignFields: [String: Data] = [:]

    func publish() {
        guard engine != nil, ledger.joined else { return }
        catchUp()
        settleHome()
        let spaces = local.spaces()
        if !local.spacesOn, spaces.count > 1 { local.showSpaces() }
        let now = Date()
        var due: [String] = []
        let pages = local.openTabs()
        let groups = local.openGroups(for: pages)
        let last: DeviceTabs?
        if let deviceData = ledger.values[ledger.deviceKey] {
            if let cached = cachedDeviceTabs, cached.data == deviceData {
                last = cached.tabs
            } else if let decoded = ICloudMerge.decode(DeviceTabs.self, deviceData) {
                cachedDeviceTabs = (deviceData, decoded)
                last = decoded
            } else {
                last = nil
            }
        } else {
            last = nil
        }
        let deviceName = local.deviceName
        if last?.tabs != pages || last?.groups != groups || last?.name != deviceName || last?.platform != "macos" {
            let deviceTabs = DeviceTabs(name: deviceName, platform: "macos", at: now, tabs: pages, groups: groups)
            if let data = ICloudMerge.outgoing(deviceTabs, over: nil, shape: .device),
               ledger.offer(ledger.deviceKey, data, now: now) {
                cachedDeviceTabs = (data, deviceTabs)
                due.append(ledger.deviceKey)
            }
        }
        func put<T: Encodable>(_ key: String, _ value: T, _ shape: ICloudMerge.Shape) {
            let existing = ledger.values[key]
            let over: Data?
            if let existing, noForeignFields[key] == existing {
                over = nil
            } else {
                over = existing
            }
            if let data = ICloudMerge.outgoing(value, over: over, shape: shape) {
                if over == nil { noForeignFields[key] = data }
                if ledger.offer(key, data, now: now) { due.append(key) }
            }
        }
        if let existing = ledger.values["spaces"], let cached = cachedSpaces, cached.data == existing, cached.value == spaces {
        } else {
            put("spaces", spaces.map(ICloudMerge.forCloud), .spaces)
            if let current = ledger.values["spaces"] { cachedSpaces = (current, spaces) }
        }
        for space in spaces {
            let folders = local.pinFolders(space.id)
            let key = ICloudMerge.foldersKey(space.id)
            if !folders.isEmpty || ledger.values[key] != nil {
                if let existing = ledger.values[key], let cached = cachedFolders[space.id],
                   cached.data == existing, cached.value == folders {
                } else {
                    put(key, folders.map(ICloudMerge.forCloud), .folders)
                    if let current = ledger.values[key] { cachedFolders[space.id] = (current, folders) }
                }
            }
            let pins = local.pins(space.id)
            let pinsKey = "pins." + space.id.uuidString
            if let existing = ledger.values[pinsKey], let cached = cachedPins[space.id],
               cached.data == existing, cached.value == pins {
            } else {
                put(pinsKey, pins, .pins)
                if let current = ledger.values[pinsKey] { cachedPins[space.id] = (current, pins) }
            }
        }
        let dropped = offerBookmarks(local.bookmarks(), now: now, into: &due)
        let settings = local.settings()
        if let existing = ledger.values["settings"], let cached = cachedSettings,
           cached.data == existing, cached.value == settings {
        } else {
            put("settings", settings, .settings)
            if let current = ledger.values["settings"] { cachedSettings = (current, settings) }
        }
        if !dropped.isEmpty {
            engine?.delete(dropped)
            save()
        }
        guard !due.isEmpty else { return }
        save()
        engine?.save(due)
    }

    /// With spaces off, the home the other devices show (idea 1457): see
    /// ICloudMerge.home. Before anything goes up, so the spaces and pins
    /// that go are the ones after it. Once: from then on the home here
    /// isn't the first space.
    private func settleHome() {
        guard !local.spacesOn, local.home() == Space.firstID,
              let data = ledger.values["spaces"],
              let cloud = ICloudMerge.decode([Space].self, data) else { return }
        let local = self.local
        guard let space = ICloudMerge.home(here: local.home(), cloud: cloud, local: local.spaces(),
                                           holds: { !local.pins($0).isEmpty || !local.pinFolders($0).isEmpty })
        else { return }
        local.take(home: space)
    }

    /// The bookmarks, offered: one record while they fit, several past
    /// the budget (ICloudMerge.splitBookmarks). Nothing goes when the list
    /// is what the parts already say, however they were cut by the device
    /// that wrote them. Returns the parts that are no more.
    private func offerBookmarks(_ roots: [Bookmark], now: Date, into due: inout [String]) -> [String] {
        let kept = ICloudMerge.bookmarksParts(in: ledger.values)
        let keptData = kept.map(\.data)
        if let cached = cachedBookmarks, !keptData.isEmpty, cached.parts == keptData, cached.value == roots {
            return []
        }
        let last = ICloudMerge.joinBookmarks(keptData)
        guard let whole = ICloudMerge.outgoing(roots, over: last, shape: .bookmarks) else { return [] }
        if whole == last {
            cachedBookmarks = (keptData, roots)
            return []
        }
        let parts = ICloudMerge.splitBookmarks(whole)
        for (n, data) in parts.enumerated() {
            let key = ICloudMerge.bookmarksKey(n + 1)
            if ledger.offer(key, data, now: now) { due.append(key) }
        }
        let gone = kept.map(\.key).filter { (ICloudMerge.bookmarksPart($0) ?? 0) > parts.count }
        for key in gone { ledger.removed(key) }
        cachedBookmarks = (parts, roots)
        return gone
    }

    // MARK: what comes in

    struct ArrivedItem: Sendable {
        let key: String
        let data: Data
        let at: Date
        let fields: Data?
        let canonical: Data?
        let hasForeign: Bool
    }

    nonisolated static func prepareArrival(key: String, data: Data, at: Date, fields: Data?) -> ArrivedItem {
        let parsed = canonicalWithForeign(key, data)
        return ArrivedItem(key: key, data: data, at: at, fields: fields, canonical: parsed?.canonical, hasForeign: parsed?.hasForeign ?? false)
    }

    func arrived(_ key: String, data: Data, at stamp: Date, fields: Data?) {
        let item = Self.prepareArrival(key: key, data: data, at: stamp, fields: fields)
        arrivedBatch([item], removed: [])
    }

    func arrivedBatch(_ items: [ArrivedItem], removed: [String]) {
        guard !items.isEmpty || !removed.isEmpty else { return }
        var staleKeys: [String] = []
        var takenKeys: [String] = []
        var bookmarksDirty = false
        for item in items {
            let key = item.key
            if let fields = item.fields { ledger.fields[key] = fields }
            guard let canonical = item.canonical else { continue }
            if !item.hasForeign {
                noForeignFields[key] = canonical
            } else {
                noForeignFields.removeValue(forKey: key)
            }
            if !ledger.joined {
                ledger.values[key] = canonical
                ledger.at[key] = item.at
                raw[key] = item.data
                continue
            }
            switch ledger.arrive(key, canonical: canonical, at: item.at) {
            case .stale:
                staleKeys.append(key)
            case .taken:
                raw[key] = item.data
                if ICloudMerge.bookmarksPart(key) != nil {
                    bookmarksDirty = true
                } else {
                    takenKeys.append(key)
                }
            }
        }
        for key in removed {
            ledger.removed(key)
            noForeignFields.removeValue(forKey: key)
            if key.hasPrefix("device.") { others[String(key.dropFirst("device.".count))] = nil }
            if ledger.joined, key != "bookmarks", ICloudMerge.bookmarksPart(key) != nil {
                bookmarksDirty = true
            }
        }
        if ledger.joined {
            var seenKeys = Set<String>()
            let ordered = takenKeys.filter { seenKeys.insert($0).inserted }.sorted { order($0) < order($1) }
            for key in ordered {
                apply(key, joining: false)
            }
            if bookmarksDirty {
                apply("bookmarks", joining: false)
            }
            if !staleKeys.isEmpty {
                engine?.save(staleKeys)
            }
        }
        save()
    }

    private var raw: [String: Data] = [:]

    nonisolated private static func shape(for key: String) -> ICloudMerge.Shape? {
        if key.hasPrefix("device.") { return .device }
        if key.hasPrefix("pins.") { return .pins }
        if key.hasPrefix("pinfolders.") { return .folders }
        if key == "spaces" { return .spaces }
        if ICloudMerge.bookmarksPart(key) != nil { return .bookmarks }
        if key == "settings" { return .settings }
        return nil
    }

    nonisolated private static func canonicalWithForeign(_ key: String, _ data: Data) -> (canonical: Data, hasForeign: Bool)? {
        guard let shape = shape(for: key) else {
            return (data, true)
        }
        let readable: Bool
        switch shape {
        case .device: readable = ICloudMerge.decode(DeviceTabs.self, data) != nil
        case .pins: readable = ICloudMerge.decode([PinDef].self, data) != nil
        case .folders: readable = ICloudMerge.decode([PinFolder].self, data) != nil
        case .spaces: readable = ICloudMerge.decode([Space].self, data) != nil
        case .bookmarks: readable = ICloudMerge.decode([Bookmark].self, data) != nil
        case .settings: readable = ICloudMerge.decode(SharedSettings.self, data) != nil
        }
        guard readable,
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let canonical = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
        else { return nil }
        let foreign = shape == .device ? false : ICloudMerge.hasForeignKeys(object, shape: shape)
        return (canonical, foreign)
    }

    /// The value kept for a key, made this Mac's.
    private func apply(_ key: String, joining: Bool) {
        guard let data = ledger.values[key] else { return }
        let came = raw.removeValue(forKey: key) ?? data
        if key.hasPrefix("device.") {
            let id = String(key.dropFirst("device.".count))
            guard id != ledger.device, let tabs = ICloudMerge.decode(DeviceTabs.self, data) else { return }
            others[id] = tabs
        } else if key.hasPrefix("pins."), let space = UUID(uuidString: String(key.dropFirst("pins.".count))) {
            guard local.spaces().contains(where: { $0.id == space }),
                  var defs = ICloudMerge.decode([PinDef].self, data) else { return }
            let mine = local.pins(space)
            // An empty list over pins this Mac has (#1764): kept, and put
            // back in iCloud over it (`refuseEmpty`).
            if !joining, defs.isEmpty, !mine.isEmpty {
                refuseEmpty([key: ICloudMerge.outgoing(mine, over: nil, shape: .pins)])
                return
            }
            defs = ICloudMerge.carryRows(defs, raw: came, local: mine)
            if joining { defs = ICloudMerge.union(pins: defs, mine) }
            // A pin keeps its folder's id even while that folder isn't
            // here yet (its record still to come, or never): it is drawn
            // at the top of the rows until the folder comes, then in it.
            if defs != mine { local.adopt(pins: defs, space: space) }
            if ICloudMerge.bringsRows(defs) { local.showRows() }
        } else if key.hasPrefix("pinfolders."), let space = UUID(uuidString: String(key.dropFirst("pinfolders.".count))) {
            guard local.spaces().contains(where: { $0.id == space }),
                  let theirs = ICloudMerge.decode([PinFolder].self, data) else { return }
            let mine = local.pinFolders(space)
            // Every folder here, or several at once, taken away by another
            // device's list (idea 1608): kept, and put back in iCloud.
            if !joining, ICloudMerge.dropsFolders(theirs: theirs, mine: mine) {
                refuseEmpty([key: ICloudMerge.outgoing(mine.map(ICloudMerge.forCloud), over: nil, shape: .folders)])
                return
            }
            let folders = ICloudMerge.adopt(folders: theirs, local: mine, joining: joining)
            if folders != mine { local.adopt(pinFolders: folders, space: space) }
        } else if key == "spaces" {
            guard let theirs = ICloudMerge.decode([Space].self, data) else { return }
            let before = local.spaces()
            // No spaces at all is never a choice (there is always one): a
            // list that didn't read on the device that wrote it.
            if !joining, theirs.isEmpty, !before.isEmpty {
                refuseEmpty(["spaces": ICloudMerge.outgoing(before.map(ICloudMerge.forCloud), over: nil, shape: .spaces)])
                return
            }
            // Several of this Mac's spaces gone at once (idea 1458): a list
            // written by a device that hadn't read its own — a new install,
            // a spaces.json that didn't read — far likelier than spaces
            // deleted one after another elsewhere while this Mac was away.
            // Taken, each would be deleted here with its tabs, pins and
            // folders. Refused as an empty list is: ours stay, and go back.
            if !joining, ICloudMerge.dropsSeveral(theirs: theirs, before: before) {
                refuseEmpty(["spaces": ICloudMerge.outgoing(before.map(ICloudMerge.forCloud), over: nil, shape: .spaces)])
                return
            }
            let list = ICloudMerge.adopt(spaces: joining ? ICloudMerge.union(spaces: theirs, before) : theirs, local: before,
                                         home: local.home())
            if list != before { local.adopt(spaces: list, removing: !joining) }
            // Folders and pins that came before their space did.
            for space in list where !before.contains(where: { $0.id == space.id }) {
                for key in [ICloudMerge.foldersKey(space.id), "pins." + space.id.uuidString] where ledger.values[key] != nil {
                    apply(key, joining: joining)
                }
            }
        } else if ICloudMerge.bookmarksPart(key) != nil {
            guard let whole = ICloudMerge.joinBookmarks(ICloudMerge.bookmarksParts(in: ledger.values).map(\.data)),
                  var roots = ICloudMerge.decode([Bookmark].self, whole) else { return }
            let mine = local.bookmarks()
            if !joining, roots.isEmpty, !mine.isEmpty {
                let parts = ICloudMerge.outgoing(mine, over: nil, shape: .bookmarks).map { ICloudMerge.splitBookmarks($0) } ?? []
                var keys: [String: Data?] = [:]
                for (n, part) in parts.enumerated() { keys[ICloudMerge.bookmarksKey(n + 1)] = part }
                refuseEmpty(keys)
                return
            }
            if joining { roots = ICloudMerge.union(bookmarks: roots, mine) }
            if roots != mine { local.adopt(bookmarks: roots) }
        } else if key == "settings" {
            // iCloud's win, joining or not.
            if let settings = ICloudMerge.decode(SharedSettings.self, data), settings != local.settings() {
                local.adopt(settings: settings)
            }
        }
    }

    /// Another device's EMPTY list of pins, bookmarks or spaces over one
    /// this Mac has (#1764): far likelier a list that didn't read, or a
    /// device that hadn't loaded its own yet, than every one taken away at
    /// once. Not taken: what is here stays, and goes up again stamped after
    /// the empty one, so it wins on every device and the folder sync (a
    /// bridge Mac, Sync.swift) never sees anything removed to pass on. As
    /// SyncMerge does for a whole kind gone at once. The price: emptying a
    /// list on purpose elsewhere (unpinning a space's last pins, deleting
    /// every bookmark) doesn't carry here, and this Mac's come back there;
    /// removing them here, or one by one elsewhere, does.
    private func refuseEmpty(_ records: [String: Data?]) {
        var due: [String] = []
        for (key, data) in records.sorted(by: { $0.key < $1.key }) {
            guard let data else { continue }
            let after = (ledger.at[key] ?? .distantPast).addingTimeInterval(0.001)
            ledger.values[key] = data
            ledger.at[key] = max(Date(), after)
            due.append(key)
        }
        guard !due.isEmpty else { return }
        save()
        engine?.save(due)
    }

    /// A record gone from iCloud.
    func removed(_ key: String) {
        ledger.removed(key)
        if key.hasPrefix("device.") { others[String(key.dropFirst("device.".count))] = nil }
        // A part gone: the list is what the others say.
        if ledger.joined, key != "bookmarks", ICloudMerge.bookmarksPart(key) != nil { apply("bookmarks", joining: false) }
        save()
    }

    /// The engine's record for a key, to send: its JSON and its stamp.
    func outgoing(_ key: String) -> (data: Data, at: Date, fields: Data?)? {
        guard let data = ledger.values[key] else { return nil }
        return (data, ledger.at[key] ?? Date(), ledger.fields[key])
    }

    /// Saved in iCloud: the server's fields for next time.
    func saved(_ key: String, fields: Data?) {
        ledger.fields[key] = fields
        save()
    }

    /// A save refused for another version on the server: the newer stays.
    func conflict(_ key: String, serverData: Data?, serverAt: Date, fields: Data?) {
        ledger.fields[key] = fields
        if ledger.oursWins(key, serverAt: serverAt) {
            engine?.save([key])
            save()
        } else if let serverData {
            ledger.at[key] = nil
            arrived(key, data: serverData, at: serverAt, fields: fields)
        }
    }

    /// The record's fields are stale (it was deleted on the server): sent
    /// again as new.
    func forgetFields(_ key: String) {
        ledger.fields[key] = nil
        engine?.save([key])
        save()
    }

    func engineState(_ state: Data?) {
        guard ledger.state != state else { return }
        ledger.state = state
        save()
    }

    func synced() {
        lastSynced = Date()
    }

    func failed(_ message: String) {
        problem = message
        uploadFailed = true
    }

    /// Records went up and none failed: a line about one that did is out
    /// of date.
    func sent() {
        if uploadFailed { problem = nil; uploadFailed = false }
        synced()
    }

    private var uploadFailed = false

    /// Signed in, out, or as someone else.
    func accountChanged(_ now: Account) {
        switch now {
        case .signedIn:
            noted(now)
            problem = nil
            // Arrives as a CloudKit callback: joining awaits a fetch, so
            // it starts detached (see `detach`).
            detach { await $0.join() }
        case .signedOut, .restricted, .offForSearch:
            // Another person's iCloud, or none: nothing of the last one stays.
            noted(now)
            ledger = ledger.fresh()
            others = [:]
            save()
        case .needsAttention, .unreachable:
            noted(now)
        case .unknown:
            recheck()
        }
    }

    /// Search's zone deleted from another device: everything starts again,
    /// as a device joining.
    /// Search's zone deleted, from another device (Delete Search's data
    /// from iCloud) or in iCloud's settings: sync turns off here and says
    /// why. The zone isn't made again and nothing goes back up; what is on
    /// this Mac stays (SYNC.md).
    func zoneGone() {
        guard on else { return }
        engine?.close()
        stop()
        on = false
        defaults.removeObject(forKey: ICloudSync.onKey)
        defaults.set(ICloudSync.deletedElsewhere, forKey: ICloudSync.offKey)
        ledger = ledger.fresh()
        save()
        others = [:]
        lastSynced = nil
        problem = nil
    }

    static let deletedElsewhere = "Off: Search's data was deleted from iCloud, on another device. Turn on to start again"

    /// Why it is off, when it turned itself off.
    var offReason: String? { on ? nil : defaults.string(forKey: ICloudSync.offKey) }

    // MARK: kept on disk

    private var saving = false

    private func save() {
        guard let file, !saving else { return }
        saving = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.saving = false
                let snapshot = self.ledger
                Disk.write(file) { try? JSONEncoder().encode(snapshot) }
            }
        }
    }

    private func load() -> ICloudLedger? {
        guard let file, let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(ICloudLedger.self, from: data) else { return nil }
        let own = saved.claimed(by: mac).deviceKey
        for (key, value) in saved.values where key.hasPrefix("device.") && key != own {
            if let tabs = ICloudMerge.decode(DeviceTabs.self, value) { others[String(key.dropFirst("device.".count))] = tabs }
        }
        return saved
    }

    // MARK: for Settings and the menus

    /// The other devices with something open, newest first.
    var devices: [(id: String, tabs: DeviceTabs)] {
        others.filter { !$0.value.tabs.isEmpty }
            .sorted { $0.value.at > $1.value.at }
            .map { ($0.key, $0.value) }
    }

    static func title(_ device: DeviceTabs) -> String {
        device.name.isEmpty
            ? (device.platform == "ios"
               ? Language.shared.text("icloud.title.iphone", fallback: "iPhone")
               : Language.shared.text("icloud.title.mac", fallback: "Mac"))
            : device.name
    }

    /// Tabs open on the other devices that match what was typed, for the
    /// address field.
    func offers(for typed: String, limit: Int = 2) -> [Suggestion] {
        let words = typed.trimmingCharacters(in: .whitespaces).lowercased()
        guard on, words.count >= 2 else { return [] }
        var out: [Suggestion] = []
        for (_, device) in devices {
            for page in device.tabs where page.title.lowercased().contains(words) || page.url.lowercased().contains(words) {
                guard let url = URL(string: page.url) else { continue }
                out.append(Suggestion(key: Address.editable(url), title: Language.shared.format("icloud.suggestion", fallback: "On %1$@", ICloudSync.title(device)), url: url, kind: .elsewhere))
                if out.count == limit { return out }
            }
        }
        return out
    }

    /// The line under the switch.
    func summary(otherwise: String) -> String {
        let language = Language.shared
        guard available else {
            // A signed build in a test run is a build that could: it says so.
            return Store.testing && ICloudSync.entitled
                ? language.text("icloud.summary.test_run", fallback: "Off in a test run")
                : language.text("icloud.summary.unsigned", fallback: "Needs a build of Search signed for iCloud")
        }
        guard on else {
            guard let offReason else { return otherwise }
            return offReason == ICloudSync.deletedElsewhere
                ? language.text("icloud.off.deleted_elsewhere", fallback: ICloudSync.deletedElsewhere)
                : offReason
        }
        switch account {
        case .unknown: return problem.map(ICloudSync.localizedProblem) ?? language.text("icloud.summary.checking", fallback: "Checking iCloud…")
        case .signedOut, .offForSearch, .restricted, .needsAttention, .unreachable:
            return ICloudSync.localizedLine(account) ?? language.text("icloud.summary.checking", fallback: "Checking iCloud…")
        case .signedIn:
            if let problem { return language.format("icloud.summary.problem", fallback: "Signed in to iCloud · %1$@", ICloudSync.localizedProblem(problem)) }
            guard let lastSynced else { return language.text("icloud.summary.syncing", fallback: "Signed in to iCloud · syncing…") }
            let when = RelativeDateTimeFormatter().localizedString(for: lastSynced, relativeTo: Date())
            let count = devices.count
            let with = count == 0 ? "" : count == 1
                ? language.text("icloud.other_devices.one", fallback: " · 1 other device")
                : language.format("icloud.other_devices.many", fallback: " · %1$@ other devices", count)
            return language.format("icloud.summary.synced", fallback: "Signed in to iCloud · synced %1$@%2$@", when, with)
        }
    }

    /// What a record is, for the line when it can't go up.
    nonisolated static func what(_ key: String) -> String {
        if key.hasPrefix("device.") { return "open tabs" }
        if key.hasPrefix("pinfolders.") { return "pin folders" }
        if key.hasPrefix("pins.") { return "pins" }
        if ICloudMerge.bookmarksPart(key) != nil { return "bookmarks" }
        return key == "spaces" ? "spaces" : key == "settings" ? "settings" : "something"
    }

    /// The line under "Sync with iCloud" for a record that failed to go up,
    /// or nil when the engine tries again by itself (idea 1423: nothing
    /// that fails is quiet).
    nonisolated static func upload(_ key: String, failed error: CKError) -> String? {
        switch error.code {
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return nil
        default:
            let why = say(error)
            return "Couldn\u{2019}t send \(what(key)): \(why.prefix(1).lowercased() + why.dropFirst())"
        }
    }

    nonisolated static func say(_ error: Error) -> String {
        guard let error = error as? CKError else { return error.localizedDescription }
        switch error.code {
        case .notAuthenticated: return "Sign in to iCloud in System Settings to sync"
        case .quotaExceeded: return "Your iCloud is full"
        case .limitExceeded: return "Too big for iCloud to take in one piece"
        case .networkFailure, .networkUnavailable: return "Offline. Sync carries on when you're back"
        default: return error.localizedDescription
        }
    }
}

// MARK: - this Mac

/// The Personal profile's spaces, pins and bookmarks, the shared settings,
/// and every ordinary window's open tabs.
@MainActor
final class MacSide: ICloudLocal {
    var deviceName: String { Sync.macName }

    func openTabs() -> [DeviceTabs.Page] {
        // Each tab's group while groups are on (idea 1093); off, none, and
        // the record is as it was before groups.
        let grouped = Shared.prefs.usesTabGroups
        let windows = Browsers.all.filter { $0.profileID == Profile.personalID && !$0.isPopup }
        var rows: [(url: URL?, title: String, shy: Bool, pinned: Bool, group: UUID?)] = []
        for browser in windows {
            for tab in browser.tabs + browser.parkedTabs where !tab.bench {
                let group: UUID? = grouped && tab.pin == nil ? tab.groupID : nil
                rows.append((url: tab.address, title: tab.title, shy: tab.shy, pinned: tab.pin != nil, group: group))
            }
        }
        return ICloudMerge.pages(rows)
    }

    private var parkedGroupsCache: [UUID: [TabGroup]] = [:]
    private var loadingParkedGroups: Set<UUID> = []

    func openGroups(for pages: [DeviceTabs.Page]) -> [DeviceTabs.Group]? {
        guard Shared.prefs.usesTabGroups else { return nil }
        let wanted = Set(pages.compactMap(\.group))
        guard !wanted.isEmpty else { return nil }
        let windows = Browsers.all.filter { $0.profileID == Profile.personalID && !$0.isPopup }
        var all: [TabGroup] = []
        var found = Set<UUID>()
        for browser in windows {
            for group in browser.tabGroups {
                all.append(group)
                found.insert(group.id)
            }
            for (space, row) in browser.parked {
                if let groups = row.groups {
                    parkedGroupsCache[space] = groups
                    for group in groups {
                        all.append(group)
                        found.insert(group.id)
                    }
                } else if !browser.usesFiles {
                    for group in browser.readRow(space).groups ?? [] {
                        all.append(group)
                        found.insert(group.id)
                    }
                } else if let cached = parkedGroupsCache[space] {
                    for group in cached {
                        all.append(group)
                        found.insert(group.id)
                    }
                }
            }
        }
        let missing = wanted.subtracting(found)
        if !missing.isEmpty {
            var toLoad: [UUID] = []
            for browser in windows where browser.usesFiles {
                for (space, row) in browser.parked where row.groups == nil && !loadingParkedGroups.contains(space) {
                    if row.tabs.contains(where: { $0.groupID.map(missing.contains) == true }) {
                        loadingParkedGroups.insert(space)
                        toLoad.append(space)
                    }
                }
            }
            if !toLoad.isEmpty {
                let spacesToLoad = toLoad
                Task.detached(priority: .utility) { [weak self] in
                    var loaded: [UUID: [TabGroup]] = [:]
                    for space in spacesToLoad {
                        loaded[space] = Session.read(space: space).groups ?? []
                    }
                    let snapshot = loaded
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        var changed = false
                        for (space, groups) in snapshot {
                            self.loadingParkedGroups.remove(space)
                            if self.parkedGroupsCache[space] != groups {
                                self.parkedGroupsCache[space] = groups
                                if !groups.isEmpty { changed = true }
                            }
                        }
                        if changed { ICloudSync.shared.publish() }
                    }
                }
            }
        }
        return ICloudMerge.groups(all, for: pages)
    }

    func spaces() -> [Space] { Spaces.read(profile: Profile.personalID) }

    func adopt(spaces list: [Space], removing: Bool) {
        let before = spaces()
        if removing {
            for gone in before where !gone.isFirst && !list.contains(where: { $0.id == gone.id }) {
                remove(gone)
            }
        }
        // The order is iCloud's, wherever the home is in it.
        Store.settings.set(true, forKey: "spaces.orderKept")
        Spaces.write(list, profile: Profile.personalID)
    }

    /// A space deleted on another Mac: as Delete Space does here (and as
    /// the folder sync does, Sync.removeSpace).
    private func remove(_ space: Space) {
        let profile = Profile.personalID
        if let window = Browsers.all.first(where: { $0.profileID == profile && !$0.isPopup && $0.spaces.contains { $0.id == space.id } }) {
            window.deleteSpace(space.id, bySync: true)
            return
        }
        Spaces.write(Spaces.read(profile: profile).filter { $0.id != space.id }, profile: profile)
        Session.erase(space: space.id, .bySync)
        Pins.forget(space.id)
        if space.sharesSignIns != true { Spaces.erase(space.id) }
    }

    func pins(_ space: UUID) -> [PinDef] { Pins.defs(space) }

    func adopt(pins defs: [PinDef], space: UUID) {
        Pins.adopt([space: defs], in: [space], shared: Pins.shared(Profile.personalID), profile: Profile.personalID)
    }

    func pinFolders(_ space: UUID) -> [PinFolder] { PinFolders.folders(space) }

    /// Kept, and every window told, which files its rows in them.
    func adopt(pinFolders folders: [PinFolder], space: UUID) { PinFolders.set(space, folders, from: nil) }

    /// Only where the switch was never touched: a choice made here stands.
    func showRows() {
        let prefs = Shared.prefs
        guard !prefs.listsPins, Store.settings.object(forKey: "pins.list") == nil else { return }
        prefs.listsPins = true
    }

    /// Spaces from another Mac (idea 1457): a new install has them off,
    /// and showed one space, the other Mac's Personal pins, and no spaces.
    /// Only where the switch was never touched: a choice made here stands.
    func showSpaces() {
        let prefs = Shared.prefs
        guard !prefs.usesSpaces, Store.settings.object(forKey: "spaces") == nil else { return }
        prefs.usesSpaces = true
    }

    func bookmarks() -> [Bookmark] { Profiles.bookmarks(Profile.personalID).roots }

    func adopt(bookmarks roots: [Bookmark]) { Profiles.bookmarks(Profile.personalID).adopt(roots) }

    func settings() -> SharedSettings { ICloudMerge.settings(Shared.prefs) }

    func adopt(settings: SharedSettings) { ICloudMerge.apply(settings, to: Shared.prefs) }

    var spacesOn: Bool { Shared.prefs.usesSpaces }

    func home() -> UUID { Spaces.home(of: Profile.personalID) }

    func take(home space: UUID) {
        let profile = Profile.personalID
        let old = home()
        guard old != space, spaces().contains(where: { $0.id == space }) else { return }
        Profiles.shared.rehome(profile, to: space)
        let windows = Browsers.all.filter { $0.profileID == profile && !$0.isPopup }
        for window in windows { window.followHome(from: old) }
        // The old home, its tabs gone with the windows: as an import leaves
        // an untouched home (Browser.takeArc), it goes. One still holding
        // something (no window open to carry its tabs) stays, a space like
        // any other.
        if let window = windows.first(where: { $0.spaces.contains { $0.id == old } }), window.isUntouched(old) {
            window.deleteSpace(old)
        }
    }
}

// MARK: - CloudKit

/// CKSyncEngine on the private database, handing everything to ICloudSync.
/// Made only by a build signed for iCloud, with the switch on; never in a
/// test run.
final class CloudKitEngine: ICloudEngine, CKSyncEngineDelegate, @unchecked Sendable {
    nonisolated static let zoneID = CKRecordZone.ID(zoneName: ICloudSync.zoneName, ownerName: CKCurrentUserDefaultName)

    // Read from CKSyncEngine's own queue as well as the main thread; set
    // once, and cleared only by close().
    nonisolated(unsafe) private weak var owner: ICloudSync?
    nonisolated(unsafe) private var container: CKContainer
    nonisolated(unsafe) private var engine: CKSyncEngine!

    @MainActor
    init(owner: ICloudSync, state: Data?) {
        self.owner = owner
        container = CKContainer(identifier: ICloudSync.containerID)
        let serialization = state.flatMap { try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0) }
        var config = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                                                stateSerialization: serialization, delegate: self)
        config.automaticallySync = true
        engine = CKSyncEngine(config)
        if serialization == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: CloudKitEngine.zoneID))])
        }
        // CloudKit's pushes, so a change elsewhere arrives without waiting.
        NSApp.registerForRemoteNotifications()
    }

    nonisolated private static func id(_ key: String) -> CKRecord.ID { CKRecord.ID(recordName: key, zoneID: zoneID) }

    func save(_ keys: [String]) {
        engine.state.add(pendingRecordZoneChanges: keys.map { .saveRecord(CloudKitEngine.id($0)) })
    }

    func delete(_ keys: [String]) {
        engine.state.add(pendingRecordZoneChanges: keys.map { .deleteRecord(CloudKitEngine.id($0)) })
    }

    func fetch() async throws { try await engine.fetchChanges() }

    func send() async throws { try await engine.sendChanges() }

    func eraseZone() async throws {
        engine.state.add(pendingDatabaseChanges: [.deleteZone(CloudKitEngine.zoneID)])
        try await engine.sendChanges()
    }

    func account() async -> ICloudSync.Account {
        let status = try? await container.accountStatus()
        // An iCloud account on this Mac at all: "no account" for Search's
        // container then means iCloud is off for Search.
        let signedIn = status == .noAccount && FileManager.default.ubiquityIdentityToken != nil
        return ICloudSync.account(status, signedInToICloud: signedIn)
    }

    func close() { owner = nil }

    // MARK: records

    nonisolated private static func fields(of record: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    nonisolated private static func record(fields: Data) -> CKRecord? {
        guard let coder = try? NSKeyedUnarchiver(forReadingFrom: fields) else { return nil }
        coder.requiresSecureCoding = true
        defer { coder.finishDecoding() }
        return CKRecord(coder: coder)
    }

    nonisolated private static func contents(_ record: CKRecord) -> (data: Data, at: Date)? {
        guard let data = record.encryptedValues["data"] as? Data else { return nil }
        return (data, record["at"] as? Date ?? record.modificationDate ?? .distantPast)
    }

    // MARK: CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard let owner else { return }
        switch event {
        case .stateUpdate(let update):
            let data = try? JSONEncoder().encode(update.stateSerialization)
            await MainActor.run { owner.engineState(data) }
        case .accountChange(let change):
            let now: ICloudSync.Account
            switch change.changeType {
            case .signIn: now = .signedIn
            case .signOut, .switchAccounts: now = .signedOut
            @unknown default: now = .unknown
            }
            await MainActor.run { owner.accountChanged(now) }
            // Someone else's iCloud now: theirs, from the start.
            if case .switchAccounts = change.changeType { await MainActor.run { owner.accountChanged(.signedIn) } }
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == CloudKitEngine.zoneID }) {
                await MainActor.run { owner.zoneGone() }
            }
        case .fetchedRecordZoneChanges(let changes):
            let arrivals = changes.modifications.compactMap { modification -> ICloudSync.ArrivedItem? in
                let record = modification.record
                guard let found = CloudKitEngine.contents(record) else { return nil }
                return ICloudSync.prepareArrival(
                    key: record.recordID.recordName,
                    data: found.data,
                    at: found.at,
                    fields: CloudKitEngine.fields(of: record)
                )
            }
            let gone = changes.deletions.map(\.recordID.recordName)
            await MainActor.run {
                owner.arrivedBatch(arrivals, removed: gone)
                owner.synced()
            }
        case .sentRecordZoneChanges(let changes):
            let saved = changes.savedRecords.map { ($0.recordID.recordName, CloudKitEngine.fields(of: $0)) }
            var problems: [String] = []
            var actions: [@MainActor () -> Void] = []
            for failure in changes.failedRecordSaves {
                let key = failure.record.recordID.recordName
                switch failure.error.code {
                case .serverRecordChanged:
                    if let theirs = failure.error.serverRecord {
                        let found = CloudKitEngine.contents(theirs)
                        let fields = CloudKitEngine.fields(of: theirs)
                        actions.append { owner.conflict(key, serverData: found?.data, serverAt: found?.at ?? .distantPast, fields: fields) }
                    }
                case .zoneNotFound:
                    // Deleted while this Mac had something to send: it
                    // turns off, and the zone isn't made again (SYNC.md).
                    actions.append { owner.zoneGone() }
                case .unknownItem:
                    actions.append { owner.forgetFields(key) }
                default:
                    // Anything the engine won't try again says so under
                    // the switch, with which record (idea 1423).
                    if let line = ICloudSync.upload(key, failed: failure.error) { problems.append(line) }
                }
            }
            for (id, error) in changes.failedRecordDeletes where error.code != .unknownItem && error.code != .zoneNotFound {
                if let line = ICloudSync.upload(id.recordName, failed: error) { problems.append(line) }
            }
            await MainActor.run {
                for (key, fields) in saved { owner.saved(key, fields: fields) }
                for action in actions { action() }
                if let problem = problems.first { owner.failed(problem) } else if !saved.isEmpty { owner.sent() }
            }
        default:
            break
        }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let pending = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        guard !pending.isEmpty else { return nil }
        guard let owner else { return nil }
        var saveNames: [String] = []
        for change in pending {
            if case .saveRecord(let id) = change { saveNames.append(id.recordName) }
        }
        let snapshot: [String: (data: Data, at: Date, fields: Data?)] = await MainActor.run {
            var out: [String: (data: Data, at: Date, fields: Data?)] = [:]
            out.reserveCapacity(saveNames.count)
            for name in saveNames {
                if let entry = owner.outgoing(name) { out[name] = entry }
            }
            return out
        }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { id in
            guard let out = snapshot[id.recordName] else {
                syncEngine.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
                return nil
            }
            let record = out.fields.flatMap { CloudKitEngine.record(fields: $0) }
                ?? CKRecord(recordType: ICloudSync.recordType, recordID: id)
            record.encryptedValues["data"] = out.data as NSData
            record["at"] = out.at as NSDate
            return record
        }
    }
}
