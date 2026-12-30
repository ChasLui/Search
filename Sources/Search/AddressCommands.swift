import Foundation

// The address field doubles as the most basic kind of command line: a
// handful of words that mean "go here in the app" rather than "go here on
// the web". Only the whole word runs on Return, so a search that starts
// with one still searches; part of a word is just offered lower in the
// list. On unless turned off (Settings › Spaces & Pins › Opening and
// starting › Address bar commands), since 25 Nov 2026 (Drice): whoever
// wants "settings" alone sent to their search engine turns it off.
//
// With it on, every menu command (Shortcuts.swift's Command) is offered
// too, as in Arc's Command Bar, found by the words of its name, and every
// Settings page by its name: under what was typed, so Return still goes
// where it went, and run through the menu's own action.

@MainActor
enum AddressCommand: Equatable {
    case settings
    case newTab
    case openBlankTab
    case newPrivateTab
    case newSpace
    case bookmarks
    case history
    case downloads
    case passwords
    case toggleSidebar
    /// A menu command, by its id in Command.all.
    case menu(String)
    /// A Settings page, opened on that page.
    case page(SettingsPanel.Page)
    /// An installed extension's button, pressed as a click on it in the row
    /// would (Extensions.press), by its id and the name the row reads.
    case extensionButton(id: String, name: String)

    /// The words, which run on Return when typed whole.
    static let allCases: [AddressCommand] = [
        .settings, .newTab, .newPrivateTab, .newSpace, .bookmarks, .history, .downloads, .passwords, .toggleSidebar,
    ]

    /// What you'd type to reach it. The first is what the list shows.
    var aliases: [String] {
        let english: [String]
        switch self {
        case .settings: english = ["settings", "preferences"]
        case .newTab: english = ["new tab"]
        case .openBlankTab: english = ["open blank tab"]
        case .newPrivateTab: english = ["new private tab", "private tab"]
        case .newSpace: english = ["new space"]
        case .bookmarks: english = ["bookmarks"]
        case .history: english = ["history"]
        case .downloads: english = ["downloads"]
        case .passwords: english = ["passwords"]
        case .toggleSidebar: english = ["toggle sidebar", "sidebar"]
        case .menu(let id): english = [Command.named(id)?.title ?? id]
        case .page(let page): english = ["\(page.title) Settings"]
        case .extensionButton(_, let name): english = ["Open \(name)"]
        }
        guard Language.shared.effective == .simplifiedChinese else { return english }
        let chinese: [String]
        switch self {
        case .settings: chinese = ["设置", "偏好设置"]
        case .openBlankTab: chinese = ["打开空白标签页"]
        case .extensionButton(_, let name): chinese = ["打开\(name)"]
        case .newTab: chinese = ["新建标签页", "新标签页"]
        case .newPrivateTab: chinese = ["新建无痕标签页", "无痕标签页"]
        case .newSpace: chinese = ["新建空间"]
        case .bookmarks: chinese = ["书签"]
        case .history: chinese = ["历史记录"]
        case .downloads: chinese = ["下载"]
        case .passwords: chinese = ["密码"]
        case .toggleSidebar: chinese = ["切换侧边栏", "侧边栏"]
        case .menu(let id):
            chinese = [Command.named(id)?.localizedTitle ?? english[0]]
        case .page(let page): chinese = ["\(page.localizedTitle)设置"]
        }
        return chinese + english
    }

    var title: String {
        switch self {
        case .menu, .page, .extensionButton: return aliases[0]
        default: return aliases[0].localizedCapitalized
        }
    }

    /// The menu command that does the same, whose key the row shows.
    var commandID: String? {
        switch self {
        case .settings: return "app.settings"
        case .newTab: return "file.newTab"
        case .newPrivateTab: return "file.newPrivateTab"
        case .bookmarks: return "bookmarks.show"
        case .history: return "history.show"
        case .downloads: return "history.downloads"
        case .passwords: return "app.passwords"
        case .toggleSidebar: return "view.sidebar"
        case .menu(let id): return id
        case .openBlankTab, .newSpace, .page, .extensionButton: return nil
        }
    }

    /// Its key as it stands, as the menu writes it: "⇧⌘N".
    var key: String? { commandID.flatMap { ShortcutStore.shared.key(for: $0)?.display } }

    /// Some only mean something once the feature behind them is even on.
    func available(in browser: Browser) -> Bool {
        switch self {
        case .newSpace: return browser.prefs.usesSpaces
        case .menu(let id): return Self.offers(id, in: browser)
        case .page(let page): return page != .ai || AI.shipped
        case .extensionButton(let id, _):
            guard #available(macOS 15.4, *) else { return false }
            return Extensions.of(browser.profileID).buttons.contains { $0.id == id && $0.enabled }
        default: return true
        }
    }

    func run(on browser: Browser) {
        switch self {
        case .settings: browser.tuning = true
        case .newTab: browser.newTabByHand()
        case .openBlankTab: browser.openBlankTabFromMenu()
        case .newPrivateTab: browser.newShyTab()
        case .newSpace: browser.askForSpace()
        case .bookmarks: browser.bookmarking = true
        case .history: browser.recalling = true
        case .downloads: browser.showDownloads()
        case .passwords: browser.managing = true
        case .toggleSidebar: browser.toggleSidebar()
        case .menu(let id): Command.named(id)?.run(browser)
        case .page(let page):
            browser.settingsPage = page
            browser.tuning = true
        case .extensionButton(let id, _):
            if #available(macOS 15.4, *) { Extensions.of(browser.profileID).press(id, in: browser) }
        }
    }

    private struct NearEntry {
        let command: AddressCommand
        let aliases: [String]
        let words: [String]
    }

    private struct ListedEntry {
        let command: AddressCommand
        let commandID: String?
        let names: [String]
        let wordLists: [[String]]
        let asciiLo: UInt64
        let asciiHi: UInt64
    }

    private struct CommandIndex {
        let language: InterfaceLanguage
        let exactMap: [String: AddressCommand]
        let nearEntries: [NearEntry]
        let listedEntries: [ListedEntry]
    }

    private static var cachedIndex: CommandIndex?

    private static func currentIndex() -> CommandIndex {
        let language = Language.shared.effective
        if let cached = cachedIndex, cached.language == language { return cached }

        var exactMap: [String: AddressCommand] = [:]
        var nearEntries: [NearEntry] = []
        nearEntries.reserveCapacity(allCases.count)
        for command in allCases {
            let list = command.aliases
            for alias in list where exactMap[alias] == nil {
                exactMap[alias] = command
            }
            let words = list.flatMap { $0.split(separator: " ").map(String.init) }
            nearEntries.append(NearEntry(command: command, aliases: list, words: words))
        }

        let candidates = Command.all.map { AddressCommand.menu($0.id) }
            + SettingsPanel.Page.allCases.map { AddressCommand.page($0) }
        var listedEntries: [ListedEntry] = []
        listedEntries.reserveCapacity(candidates.count)
        for candidate in candidates {
            let commandID = candidate.commandID
            let names = candidate.aliases.map { $0.lowercased().replacingOccurrences(of: "…", with: "") }
            let extra = commandID.map { extraWords(for: $0) } ?? ""
            var wordLists: [[String]] = []
            wordLists.reserveCapacity(names.count)
            var asciiLo: UInt64 = 0
            var asciiHi: UInt64 = 0
            for name in names {
                let words = (extra.isEmpty ? name : name + " " + extra).split(separator: " ").map(String.init)
                for w in words {
                    if let first = w.utf8.first, first < 128 {
                        if first < 64 { asciiLo |= UInt64(1) &<< first } else { asciiHi |= UInt64(1) &<< (first &- 64) }
                    }
                }
                wordLists.append(words)
            }
            listedEntries.append(ListedEntry(command: candidate, commandID: commandID, names: names, wordLists: wordLists, asciiLo: asciiLo, asciiHi: asciiHi))
        }

        let built = CommandIndex(language: language, exactMap: exactMap, nearEntries: nearEntries, listedEntries: listedEntries)
        cachedIndex = built
        return built
    }

    private static func normalizedNeedle(_ typed: String) -> String {
        let utf8 = typed.utf8
        guard let first = utf8.first, let last = utf8.last else { return "" }
        if first > 0x20 && first < 0x7F && last > 0x20 && last < 0x7F {
            var clean = true
            for b in utf8 {
                if b >= 0x80 || (b >= 0x41 && b <= 0x5A) { clean = false; break }
            }
            if clean { return typed }
        }
        return typed.trimmingCharacters(in: .whitespaces).lowercased()
    }

    private static func minimumLength(for needle: String) -> Int {
        for b in needle.utf8 where b >= 0x80 {
            return needle.unicodeScalars.contains { $0.properties.isIdeographic } ? 2 : 3
        }
        return 3
    }

    static func matching(_ typed: String, in browser: Browser) -> AddressCommand? {
        let needle = normalizedNeedle(typed)
        guard !needle.isEmpty else { return nil }
        let index = currentIndex()
        guard let found = index.exactMap[needle], found.available(in: browser) else { return nil }
        return found
    }

    static func near(_ typed: String, in browser: Browser) -> AddressCommand? {
        let needle = normalizedNeedle(typed)
        let minimum = minimumLength(for: needle)
        guard needle.count >= minimum else { return nil }
        let index = currentIndex()
        if let exact = index.exactMap[needle], exact.available(in: browser) { return nil }

        for entry in index.nearEntries {
            if entry.aliases.contains(where: { $0.hasPrefix(needle) })
                || entry.words.contains(where: { $0.hasPrefix(needle) }),
               entry.command.available(in: browser) {
                return entry.command
            }
        }
        for entry in index.nearEntries {
            if entry.words.contains(where: { Fuzzy.abbreviates(needle, $0) }),
               entry.command.available(in: browser) {
                return entry.command
            }
        }
        let letters = Array(needle.utf8)
        guard letters.count >= 4 else { return nil }
        for entry in index.nearEntries {
            if entry.aliases.contains(where: { Fuzzy.nearly(letters, in: $0) }),
               entry.command.available(in: browser) {
                return entry.command
            }
        }
        return nil
    }

    /// Menu commands that make no sense from the field: it is already open,
    /// there is nothing found to step through, or they are shortcut-only.
    private static let unoffered: Set<String> = [
        "file.openAddress", "edit.findNext", "edit.findPrevious", Command.recentTabs, "tabs.search",
        Command.downloadsPanel, Command.extensions,
    ]
    /// Those the menu greys out without a web page in front.
    private static let needsPage: Set<String> = [
        "file.share", "file.savePage", "file.exportPDF", "file.print", "edit.copyCleanLink", "view.reader",
        "view.translate", "view.translateMode", "view.translateSelection",
        "view.summarize", "view.ask", "tabs.duplicate", "tabs.copyAddress", "tabs.copyMarkdown", "bookmarks.add",
        "view.style", "view.developerMode", "tabs.sleep",
    ]
    /// More words for a few, the ones other browsers use.
    private static let alsoCalled: [String: String] = [
        "view.reader": "reader view", "tabs.mute": "mute", "view.float": "picture in picture pip",
        "view.translate": "immersive bilingual translate page",
        "view.translateMode": "bilingual replace translation mode",
        "view.translateSelection": "translate selected text popup",
        "view.inspector": "devtools developer tools", "bookmarks.add": "bookmark", "view.hide": "zapper",
        "view.style": "boost css", "view.developerMode": "dev localhost cache inspector",
        "tabs.sleep": "discard suspend hibernate", "view.look": "light theme appearance",
    ]
    /// Chinese aliases for menu commands whose phrasing varies across browsers.
    private static let alsoCalledChinese: [String: String] = [
        "view.reader": "阅读器 阅读视图",
        "view.translate": "沉浸式翻译 双语对照 翻译网页",
        "view.translateMode": "双语 仅译文 切换翻译模式",
        "view.translateSelection": "划词翻译 翻译选中文本",
        "tabs.mute": "静音 停止声音",
        "view.float": "画中画 悬浮视频",
        "view.inspector": "开发者工具 网页检查器 调试",
        "bookmarks.add": "添加书签 收藏",
        "view.hide": "隐藏元素 屏蔽元素",
        "view.style": "样式 网站样式",
        "view.developerMode": "开发者 开发者模式 调试 本地 缓存 检查器",
        "view.alwaysOnTop": "置顶 窗口置顶 始终置顶",
        "file.exportSpaces": "导出空间 备份空间",
        "file.exportBookmarks": "导出书签 备份书签",
        "file.stopAgent": "停止代理 停止智能体 断开代理",
        "tabs.visitedBack": "上一个访问 上个访问 返回标签",
        "tabs.visitedForward": "下一个访问 下个访问 前进标签",
        "tabs.closeAbove": "关闭上方 关闭上面 关闭左侧",
        "tabs.closeBelow": "关闭下方 关闭下面 关闭右侧",
        "tabs.sleep": "休眠 睡眠 挂起 标签页休眠",
        "profiles.next": "个人资料 切换个人资料 下一个个人资料",
        "profiles.previous": "个人资料 切换个人资料 上一个个人资料",
    ]

    private static func extraWords(for id: String) -> String {
        let english = alsoCalled[id] ?? ""
        guard Language.shared.effective == .simplifiedChinese else { return english }
        let chinese = alsoCalledChinese[id] ?? (id.hasPrefix("profiles.") ? "切换个人资料 配置" : "")
        if english.isEmpty { return chinese }
        if chinese.isEmpty { return english }
        return english + " " + chinese
    }

    /// A menu command, offered only where the menu has it, and enabled.
    private static func offers(_ id: String, in browser: Browser) -> Bool {
        guard let command = Command.named(id), !unoffered.contains(id) else { return false }
        let prefs = browser.prefs
        if command.section == .spaces, !prefs.usesSpaces { return false }
        if command.section == .profiles, !Profiles.shared.several { return false }
        if Command.split.contains(id) {
            guard prefs.splitView else { return false }
            if id != "tabs.split", browser.activeSplit == nil { return false }
        }
        if Command.ai.contains(id), !prefs.ai { return false }
        if Command.dusk.contains(id), !prefs.darkensPages { return false }
        if Command.archive.contains(id), prefs.tabLife == .never { return false }
        if Command.capture.contains(id), !prefs.capturesPages { return false }
        if Command.styles.contains(id), !prefs.sitesStyles || browser.active?.shy == true { return false }
        if id == "view.sitePanel", !prefs.sitesInPanel { return false }
        if id == "tabs.pinRow", !prefs.showsPinRows { return false }
        if id == "tabs.pinHome", browser.active?.awayFromPin != true { return false }
        if id == "tabs.sleep", browser.activeSplit != nil { return false }
        if id == "tabs.backHistory", browser.active?.pages(back: true).isEmpty != false { return false }
        if id == "tabs.forwardHistory", browser.active?.pages(back: false).isEmpty != false { return false }
        if id == "view.foldGroups", !browser.canFoldAllGroups { return false }
        if id == "view.unfoldGroups", !browser.canUnfoldAllGroups { return false }
        if needsPage.contains(id), browser.active?.isWeb != true { return false }
        return true
    }

    /// Extensions whose button has every typed word at the start of a word
    /// of its name or label: "bit" for Bitwarden, "dark re" for Dark
    /// Reader. Only the ones loaded with a button that can be pressed on
    /// this page, from two letters, and never for an address. Never the
    /// row Return takes.
    static func extensions(_ typed: String, in browser: Browser, limit: Int = 3) -> [AddressCommand] {
        let needle = typed.trimmingCharacters(in: .whitespaces).lowercased()
        guard #available(macOS 15.4, *), needle.count >= 2, Address.url(from: needle) == nil else { return [] }
        let asked = needle.split(separator: " ")
        var first: [AddressCommand] = [], rest: [AddressCommand] = []
        for button in Extensions.of(browser.profileID).buttons where button.enabled {
            let name = button.name.lowercased()
            let words = (name + " " + button.label.lowercased()).split(separator: " ")
            guard asked.allSatisfy({ typed in words.contains { $0.hasPrefix(typed) } }) else { continue }
            let found = AddressCommand.extensionButton(id: button.id, name: button.name)
            if name.hasPrefix(needle) { first.append(found) } else { rest.append(found) }
        }
        return Array((first + rest).prefix(limit))
    }


    static func listed(_ typed: String, in browser: Browser, limit: Int = 4) -> [AddressCommand] {
        guard limit > 0 else { return [] }
        let needle = normalizedNeedle(typed)
        let minimum = minimumLength(for: needle)
        guard needle.count >= minimum, Address.url(from: needle) == nil else { return [] }
        let index = currentIndex()
        let asked = needle.split(separator: " ")
        let taken1 = index.exactMap[needle].flatMap { $0.available(in: browser) ? $0.commandID : nil }
        let taken2 = near(needle, in: browser)?.commandID
        var queryLo: UInt64 = 0
        var queryHi: UInt64 = 0
        for word in asked {
            if let b = word.utf8.first, b < 128 {
                if b < 64 { queryLo |= UInt64(1) &<< b } else { queryHi |= UInt64(1) &<< (b &- 64) }
            }
        }
        var first: [AddressCommand] = []
        var rest: [AddressCommand] = []
        first.reserveCapacity(limit)
        rest.reserveCapacity(limit)
        for entry in index.listedEntries {
            if (entry.asciiLo & queryLo) != queryLo || (entry.asciiHi & queryHi) != queryHi { continue }
            if let id = entry.commandID, id == taken1 || id == taken2 { continue }
            let startsWithNeedle = entry.names.contains(where: { $0.hasPrefix(needle) })
            if !startsWithNeedle && rest.count >= limit { continue }
            let matches = entry.wordLists.contains { words in
                asked.allSatisfy { part in words.contains { $0.hasPrefix(part) } }
            }
            guard matches, entry.command.available(in: browser) else { continue }
            if startsWithNeedle {
                first.append(entry.command)
                if first.count == limit { return first }
            } else {
                rest.append(entry.command)
            }
        }
        if first.isEmpty { return rest }
        if rest.isEmpty { return first }
        return Array((first + rest).prefix(limit))
    }
}
