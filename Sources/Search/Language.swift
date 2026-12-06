import AppKit
import SwiftUI

enum InterfaceLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    var id: String { rawValue }

    @MainActor var title: String {
        switch self {
        case .system: return Language.shared.text("language.system", fallback: "Follow Mac")
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        }
    }
}

/// The interface language is shared by every window, but is separate from the
/// language chosen for translating web pages.
@MainActor
final class Language: ObservableObject {
    static let shared = Language()
    static let didChange = Notification.Name("SearchInterfaceLanguageDidChange")

    private static let key = "ui.language"
    static let resources: Bundle = {
        if Bundle.main.bundleURL.pathExtension == "app",
           Bundle.main.path(forResource: "en", ofType: "lproj") != nil { return .main }
        return .module
    }()

    private struct Table {
        let bundle: Bundle
        let strings: [String: String]
        let stringsLoaded: Bool
        let stringsdictKeys: Set<String>
    }

    private static var tables: [InterfaceLanguage: Table] = [:]

    @Published private(set) var selection: InterfaceLanguage
    @Published private(set) var effective: InterfaceLanguage
    private(set) var locale: Locale
    private var bundle: Bundle
    private var currentStrings: [String: String]
    private var currentStringsLoaded: Bool
    private var currentStringsdictKeys: Set<String>
    private var changes: NSObjectProtocol?

    private init() {
        let saved = Store.settings.string(forKey: Self.key).flatMap(InterfaceLanguage.init(rawValue:)) ?? .system
        let effective = Self.resolve(saved, preferred: Locale.preferredLanguages)
        let table = Self.table(for: effective)
        self.selection = saved
        self.effective = effective
        self.locale = Self.makeLocale(for: effective)
        self.bundle = table.bundle
        self.currentStrings = table.strings
        self.currentStringsLoaded = table.stringsLoaded
        self.currentStringsdictKeys = table.stringsdictKeys
        changes = NotificationCenter.default.addObserver(
            forName: NSLocale.currentLocaleDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    static func resolve(_ selection: InterfaceLanguage, preferred: [String]) -> InterfaceLanguage {
        guard selection == .system else { return selection }
        for identifier in preferred {
            let language = Locale.Language(identifier: identifier)
            switch language.languageCode?.identifier {
            case "en": return .english
            case "zh":
                if language.script?.identifier == "Hans" { return .simplifiedChinese }
                if language.script?.identifier == "Hant" || ["HK", "MO", "TW"].contains(language.region?.identifier ?? "") {
                    continue
                }
                return .simplifiedChinese
            default: continue
            }
        }
        return .english
    }

    private static func bundle(for language: InterfaceLanguage) -> Bundle {
        let localization = resources.localizations.first {
            $0.caseInsensitiveCompare(language.rawValue) == .orderedSame
        }
        let path = localization.flatMap { resources.path(forResource: $0, ofType: "lproj") }
        return path.flatMap(Bundle.init(path:)) ?? resources
    }

    private static func table(for language: InterfaceLanguage) -> Table {
        if let cached = tables[language] { return cached }
        let bundle = Self.bundle(for: language)
        let dictKeys: Set<String>
        if let dictURL = bundle.url(forResource: "Localizable", withExtension: "stringsdict"),
           let data = try? Data(contentsOf: dictURL),
           let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] {
            dictKeys = Set(dict.keys)
        } else {
            dictKeys = []
        }
        var strings: [String: String] = [:]
        var loaded = false
        if let stringsURL = bundle.url(forResource: "Localizable", withExtension: "strings"),
           let data = try? Data(contentsOf: stringsURL),
           let map = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: String] {
            strings = map
            loaded = true
            if !dictKeys.isEmpty {
                for key in dictKeys { strings.removeValue(forKey: key) }
            }
        }
        let built = Table(bundle: bundle, strings: strings, stringsLoaded: loaded, stringsdictKeys: dictKeys)
        tables[language] = built
        return built
    }

    private static func makeLocale(for effective: InterfaceLanguage) -> Locale {
        let region = Locale.current.region.map { "_\($0.identifier)" } ?? ""
        return Locale(identifier: effective.rawValue + region)
    }

    private static let chineseTable = table(for: .simplifiedChinese)

    static func matches(_ title: String, english: String) -> Bool {
        if title == english { return true }
        let table = chineseTable
        if let value = table.strings[english] { return title == value }
        if !table.stringsLoaded || table.stringsdictKeys.contains(english) {
            return title == table.bundle.localizedString(forKey: english, value: english, table: nil)
        }
        return false
    }

    func select(_ choice: InterfaceLanguage) {
        guard selection != choice else { return }
        selection = choice
        Store.settings.set(choice.rawValue, forKey: Self.key)
        refresh()
    }

    private func refresh() {
        let next = Self.resolve(selection, preferred: Locale.preferredLanguages)
        let nextLocale = Self.makeLocale(for: next)
        if next != effective {
            let table = Self.table(for: next)
            bundle = table.bundle
            currentStrings = table.strings
            currentStringsLoaded = table.stringsLoaded
            currentStringsdictKeys = table.stringsdictKeys
            locale = nextLocale
            effective = next
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        } else if nextLocale != locale {
            locale = nextLocale
            objectWillChange.send()
        }
    }

    func text(_ key: String, fallback: String) -> String {
        if let value = currentStrings[key] { return value }
        if !currentStringsLoaded || currentStringsdictKeys.contains(key) {
            let sentinel = "\u{0007}"
            let resolved = bundle.localizedString(forKey: key, value: sentinel, table: nil)
            return resolved == sentinel ? fallback : resolved
        }
        return fallback
    }

    func format(_ key: String, fallback: String, _ arguments: CVarArg...) -> String {
        String(format: text(key, fallback: fallback), locale: locale, arguments: arguments)
    }

    func count(_ key: String, _ count: Int) -> String {
        let format = bundle.localizedString(forKey: key, value: key, table: nil)
        return String(format: format, locale: locale, count)
    }
}

/// A hosting view has its own SwiftUI environment, even when it belongs to
/// a window already showing another hosting view.
struct LanguageRoot<Content: View>: View {
    @ObservedObject private var language = Language.shared
    var content: Content

    var body: some View { content.environment(\.locale, language.locale) }
}

struct CountText: View {
    @ObservedObject private var language = Language.shared
    let key: String
    let count: Int

    var body: some View { Text(language.count(key, count)) }
}
