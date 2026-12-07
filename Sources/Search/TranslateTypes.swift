import CryptoKit
import Foundation
import Security

// Immersive translation configuration, types, site rules, glossary and keychain
// storage. Apple's on-device Translation framework remains the zero-network
// default; external AI or DeepL engines are opt-in and keep their keys only in
// the data protection keychain (or in memory during tests).

/// How translated text is presented on the page.
enum TranslateDisplayMode: String, CaseIterable, Identifiable {
    /// Original text stays intact with translated paragraphs rendered cleanly beneath.
    case bilingual
    /// In-place replacement of text nodes and attributes (zero added elements).
    case replace

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .bilingual: return "translate.mode.bilingual"
        case .replace: return "translate.mode.replace"
        }
    }

    @MainActor var localizedTitle: String {
        switch self {
        case .bilingual: return Language.shared.text(titleKey, fallback: "Bilingual")
        case .replace: return Language.shared.text(titleKey, fallback: "Translation Only")
        }
    }
}

/// Visual theme for bilingual translation blocks, adapting automatically to light
/// and dark pages via currentColor and subtle translucency.
enum TranslateBilingualStyle: String, CaseIterable, Identifiable {
    case clean
    case border
    case dashed
    case weak
    case highlight
    case blur
    case italic

    var id: String { rawValue }

    var titleKey: String { "translate.style.\(rawValue)" }

    var fallbackTitle: String {
        switch self {
        case .clean: return "Clean"
        case .border: return "Left Border"
        case .dashed: return "Dashed"
        case .weak: return "Subtle"
        case .highlight: return "Highlight"
        case .blur: return "Blur to Learn"
        case .italic: return "Italic"
        }
    }

    @MainActor var localizedTitle: String {
        Language.shared.text(titleKey, fallback: fallbackTitle)
    }
}

/// Which regions of a page are translated.
enum TranslateScope: String, CaseIterable, Identifiable {
    /// Prioritizes readable content and leaves navigation chrome untouched.
    case smart
    /// Translates all eligible text and attributes across the whole page.
    case fullPage

    var id: String { rawValue }

    var titleKey: String {
        switch self {
        case .smart: return "translate.scope.smart"
        case .fullPage: return "translate.scope.full"
        }
    }

    @MainActor var localizedTitle: String {
        switch self {
        case .smart: return Language.shared.text(titleKey, fallback: "Main Content")
        case .fullPage: return Language.shared.text(titleKey, fallback: "Full Page")
        }
    }
}

/// Modifier key held while hovering a paragraph to toggle single-block translation.
enum TranslateHoverTrigger: String, CaseIterable, Identifiable {
    case option
    case control
    case shift
    case command
    case off

    var id: String { rawValue }

    var titleKey: String { "translate.hover.\(rawValue)" }

    var fallbackTitle: String {
        switch self {
        case .option: return "⌥ Option"
        case .control: return "⌃ Control"
        case .shift: return "⇧ Shift"
        case .command: return "⌘ Command"
        case .off: return "Off"
        }
    }

    @MainActor var localizedTitle: String {
        Language.shared.text(titleKey, fallback: fallbackTitle)
    }
}

/// Translation backend. `.apple` is the private, offline default.
enum TranslateEngine: String, CaseIterable, Identifiable {
    case apple
    case ollama
    case lmStudio
    case openAI
    case anthropic
    case gemini
    case openRouter
    case deepL
    case customOpenAI

    var id: String { rawValue }

    var titleKey: String { "translate.engine.\(rawValue)" }

    var fallbackTitle: String {
        switch self {
        case .apple: return "On this Mac"
        case .ollama: return "Ollama (Local)"
        case .lmStudio: return "LM Studio (Local)"
        case .openAI: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Google Gemini"
        case .openRouter: return "OpenRouter"
        case .deepL: return "DeepL"
        case .customOpenAI: return "Custom OpenAI API"
        }
    }

    @MainActor var localizedTitle: String {
        Language.shared.text(titleKey, fallback: fallbackTitle)
    }

    /// Runs on this Mac without contacting external servers.
    var isLocal: Bool {
        self == .apple || self == .ollama || self == .lmStudio
    }

    /// Uses a chat/LLM prompt rather than a fixed MT engine.
    var isLLM: Bool {
        self != .apple && self != .deepL
    }

    var needsKey: Bool {
        switch self {
        case .apple, .ollama, .lmStudio: return false
        case .openAI, .anthropic, .gemini, .openRouter, .deepL: return true
        case .customOpenAI: return false // optional for local/self-hosted gateways
        }
    }

    var supportsCustomEndpoint: Bool {
        self == .customOpenAI || self == .ollama || self == .lmStudio
    }

    var defaultModel: String {
        switch self {
        case .apple, .deepL: return ""
        case .ollama: return "qwen2.5:7b"
        case .lmStudio: return "local-model"
        case .openAI: return "gpt-4o-mini"
        case .anthropic: return "claude-haiku-4-5"
        case .gemini: return "gemini-2.5-flash"
        case .openRouter: return "google/gemini-2.5-flash"
        case .customOpenAI: return "deepseek-chat"
        }
    }

    var defaultBaseURLString: String {
        switch self {
        case .apple: return ""
        case .ollama: return "http://127.0.0.1:11434/v1"
        case .lmStudio: return "http://127.0.0.1:1234/v1"
        case .openAI: return "https://api.openai.com/v1"
        case .anthropic: return "https://api.anthropic.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .deepL: return "https://api-free.deepl.com/v2"
        case .customOpenAI: return "https://api.deepseek.com/v1"
        }
    }

    /// Loopback mock override for unit tests only.
    nonisolated(unsafe) static var mockBaseURL: URL?
}

/// Prompt tone used by LLM translation engines.
enum TranslateTone: String, CaseIterable, Identifiable {
    case accurate
    case natural
    case technical
    case concise

    var id: String { rawValue }

    var titleKey: String { "translate.tone.\(rawValue)" }

    var fallbackTitle: String {
        switch self {
        case .accurate: return "Accurate"
        case .natural: return "Natural & Fluent"
        case .technical: return "Technical Docs"
        case .concise: return "Concise"
        }
    }

    @MainActor var localizedTitle: String {
        Language.shared.text(titleKey, fallback: fallbackTitle)
    }

    var promptInstruction: String {
        switch self {
        case .accurate:
            return "Translate faithfully and clearly, preserving tone, meaning, and nuance."
        case .natural:
            return "Translate idiomatically and smoothly so it reads as natural native prose while staying accurate."
        case .technical:
            return "Translate for software engineering and technical documentation: keep API names, CLI flags, identifiers, and established technical terminology accurate."
        case .concise:
            return "Translate concisely and crisply without filler words while preserving every fact."
        }
    }
}

/// A parsed glossary entry: `source => target` or `source=target` (or a single
/// term kept verbatim).
struct TranslateGlossaryEntry: Equatable, Sendable {
    let source: String
    let target: String
}

enum TranslateGlossary {
    /// Parses newline- or comma-separated glossary lines:
    /// - `WebKit=WebKit` or `RAG => 检索增强生成`
    /// - `SwiftUI` (single term: keep verbatim)
    static func parse(_ raw: String) -> [TranslateGlossaryEntry] {
        var out: [TranslateGlossaryEntry] = []
        var seen = Set<String>()
        let separators = CharacterSet.newlines.union(CharacterSet(charactersIn: ";；"))
        for piece in raw.components(separatedBy: separators) {
            let line = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let src: String
            let dst: String
            if let arrow = line.range(of: "=>") {
                src = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                dst = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            } else if let eq = line.firstIndex(of: "=") {
                src = line[..<eq].trimmingCharacters(in: .whitespaces)
                dst = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            } else if let arrow = line.range(of: "→") {
                src = line[..<arrow.lowerBound].trimmingCharacters(in: .whitespaces)
                dst = line[arrow.upperBound...].trimmingCharacters(in: .whitespaces)
            } else {
                src = line
                dst = line
            }
            guard !src.isEmpty else { continue }
            let effectiveTarget = dst.isEmpty ? src : dst
            let key = src.lowercased()
            if seen.insert(key).inserted {
                out.append(TranslateGlossaryEntry(source: src, target: effectiveTarget))
            }
            if out.count >= 64 { break }
        }
        return out
    }

    static func promptBlock(for raw: String) -> String {
        let entries = parse(raw)
        guard !entries.isEmpty else { return "" }
        let lines = entries.map { entry in
            entry.source == entry.target
                ? "- Keep \"\(entry.source)\" verbatim"
                : "- \"\(entry.source)\" -> \"\(entry.target)\""
        }
        return "Terminology rules (always follow strictly):\n" + lines.joined(separator: "\n")
    }
}

/// Normalized host helper for per-site Always/Never translation rules.
enum TranslateSiteRule {
    static func host(from url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let raw = url.host()?.lowercased(), !raw.isEmpty
        else { return nil }
        return raw.hasPrefix("www.") && raw.count > 4 ? String(raw.dropFirst(4)) : raw
    }
}

/// API keys for optional external translation engines, kept exclusively in the
/// macOS Data Protection Keychain (or in memory during tests), never in
/// UserDefaults or logs.
@MainActor
enum TranslateKeys {
    enum Saved { case kept, unavailable, failed }

    private static let service = "com.officecommun.search.translate"
    private static var rehearsal: [String: String] = [:]

    private static func account(_ engine: TranslateEngine) -> String { "translate.\(engine.rawValue)" }

    private static func query(_ engine: TranslateEngine) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecUseDataProtectionKeychain as String: true,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account(engine)]
    }

    static var available: Bool {
        if Store.testing { return true }
        var asked = query(.openAI)
        asked[kSecReturnAttributes as String] = true
        return SecItemCopyMatching(asked as CFDictionary, nil) != errSecMissingEntitlement
    }

    static func save(_ key: String, for engine: TranslateEngine) -> Saved {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, engine != .apple else { return .failed }
        if Store.testing {
            rehearsal[account(engine)] = trimmed
            return .kept
        }
        SecItemDelete(query(engine) as CFDictionary)
        var item = query(engine)
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrSynchronizable as String] = false
        item[kSecAttrLabel as String] = "Search — \(engine.fallbackTitle) Translation Key"
        item[kSecAttrComment as String] = String(trimmed.suffix(4))
        switch SecItemAdd(item as CFDictionary, nil) {
        case errSecSuccess: return .kept
        case errSecMissingEntitlement: return .unavailable
        default: return .failed
        }
    }

    static func key(for engine: TranslateEngine) -> String? {
        if Store.testing { return rehearsal[account(engine)] }
        var asked = query(engine)
        asked[kSecReturnData as String] = true
        asked[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        guard SecItemCopyMatching(asked as CFDictionary, &found) == errSecSuccess,
              let data = found as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hint(for engine: TranslateEngine) -> String? {
        if Store.testing {
            return rehearsal[account(engine)].map { "••••" + $0.suffix(4) }
        }
        var asked = query(engine)
        asked[kSecReturnAttributes as String] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(asked as CFDictionary, &found) == errSecSuccess,
              let attributes = found as? [String: Any]
        else { return nil }
        return "••••" + (attributes[kSecAttrComment as String] as? String ?? "")
    }

    static func forget(_ engine: TranslateEngine) {
        if Store.testing {
            rehearsal[account(engine)] = nil
            return
        }
        SecItemDelete(query(engine) as CFDictionary)
    }

    static func forgetAll() {
        TranslateEngine.allCases.forEach(forget)
    }

    /// Scrubs any secret key from an error message before surfacing it in UI.
    nonisolated static func scrub(_ text: String, key: String?) -> String {
        guard let key, key.count >= 6 else { return text }
        let mask = "••••" + key.suffix(4)
        return text.replacingOccurrences(of: key, with: mask)
    }
}

/// Snapshot of translation preferences passed into the page engine and workers.
struct TranslateOptions: Equatable, Sendable {
    var mode: TranslateDisplayMode
    var style: TranslateBilingualStyle
    var scope: TranslateScope
    var engine: TranslateEngine
    var model: String
    var customEndpoint: String
    var tone: TranslateTone
    var glossary: String
    var hoverTrigger: TranslateHoverTrigger
    var inputEnabled: Bool
    var inputTarget: String
    var selectionButton: Bool
    var subtitlesEnabled: Bool

    @MainActor static func current(prefs: Preferences? = nil) -> TranslateOptions {
        let prefs = prefs ?? Shared.prefs
        let engine = prefs.translateEngine
        return TranslateOptions(
            mode: prefs.translateDisplayMode,
            style: prefs.translateBilingualStyle,
            scope: prefs.translateScope,
            engine: engine,
            model: prefs.translateModel(for: engine),
            customEndpoint: prefs.translateEndpoint(for: engine),
            tone: prefs.translateTone,
            glossary: prefs.translateGlossary,
            hoverTrigger: prefs.translateHoverTrigger,
            inputEnabled: prefs.translateInputEnabled,
            inputTarget: prefs.translateInputTarget,
            selectionButton: prefs.translateSelectionButton,
            subtitlesEnabled: prefs.translateSubtitles
        )
    }

    var effectiveModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? engine.defaultModel : trimmed
    }

    var effectiveEndpoint: String {
        let trimmed = customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? engine.defaultBaseURLString : trimmed
    }

    /// Stable, collision-free cache namespace incorporating engine, endpoint,
    /// model, tone, and SHA-256 digest of glossary.
    var cacheKeyPrefix: String {
        if engine == .apple { return "apple" }
        let endpointTag = engine.supportsCustomEndpoint ? ":" + Self.shortDigest(effectiveEndpoint) : ""
        let glossaryTag = glossary.isEmpty ? "" : ":" + Self.shortDigest(glossary)
        return "\(engine.rawValue)\(endpointTag):\(effectiveModel):\(tone.rawValue)\(glossaryTag)"
    }

    private static func shortDigest(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Curated BCP-47 language list for LLM/DeepL engines and macOS 14 fallback
/// (merged with Apple's dynamic list on macOS 15+ when using Apple Translation).
enum TranslateLanguages {
    static let common: [String] = [
        "zh-Hans", "zh-Hant", "en", "ja", "ko",
        "fr", "de", "es", "pt", "it", "ru", "ar",
        "nl", "pl", "tr", "vi", "th", "id", "ms",
        "hi", "uk", "cs", "sv", "da", "fi", "nb",
        "el", "he", "ro", "hu", "bg", "sk", "hr",
        "ca", "fa",
    ]

    static func merged(for engine: TranslateEngine, appleSupported: [String]) -> [String] {
        let pool: Set<String>
        if engine == .apple && !appleSupported.isEmpty {
            pool = Set(appleSupported)
        } else {
            pool = Set(common).union(appleSupported)
        }
        return pool.sorted {
            PageTranslator.name($0).localizedStandardCompare(PageTranslator.name($1)) == .orderedAscending
        }
    }
}
