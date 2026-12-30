import AppKit
import SwiftUI
import Translation

// Native macOS SwiftUI views for Immersive Translation:
// - `TranslateSign`: quiet badge beside a tab's title while translated.
// - `TranslateMenu`: rich Immersive Translate control popover (progress bar,
//   target language quick picker, instant Bilingual / Translation Only switch,
//   7 bilingual style presets, Main Content / Full Page scope, Show Original /
//   Retry, Always Translate Language, Always/Never Translate Site, quick
//   Hover / Subtitles toggles, honest engine & privacy footer).
// - Settings controls under Settings › Browsing › Pages › Translation.

/// The sign beside a tab's title while its page is translated: the size
/// of the other marks there, and gone with the page or Show Original.
struct TranslateSign: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var tab: Tab
    var colour: Color = Palette.muted
    /// Drawn open, for a picture of it (tests).
    var shown = false

    @State private var showing = false
    @State private var hovering = false

    var body: some View {
        if let mark = tab.translation {
            let lit = hovering || showing || shown
            Button { showing.toggle() } label: {
                Image(systemName: mark.failed ? "exclamationmark.bubble" : "translate")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(lit ? Palette.ink : colour.opacity(mark.phase == .working ? 0.45 : 0.78))
                    .frame(width: 17, height: 15)
                    .background(Palette.ink.opacity(lit ? 0.07 : 0),
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(TranslateMenu.heading(mark))
            .accessibilityLabel(TranslateMenu.heading(mark))
            .popover(isPresented: $showing, hangingFrom: .bottom) {
                TranslateMenu(tab: tab) { showing = false }
            }
            .onChange(of: showing) { _, open in
                tab.translateMenuOpen = open
            }
            .onDisappear {
                tab.translateMenuOpen = false
            }
            .animation(Motion.quick, value: hovering)
            .transition(.scale(scale: 0.5).combined(with: .opacity))
        }
    }
}

/// Immersive Translate control popover anchored to the tab's translate badge.
struct TranslateMenu: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var tab: Tab
    @ObservedObject var prefs = Shared.prefs
    let done: () -> Void

    @State private var quickLanguages: [String] = TranslateLanguages.common

    static func heading(_ mark: TranslationMark) -> String {
        let language = Language.shared
        let from = mark.from.map(PageTranslator.displayName)
        switch mark.phase {
        case .working:
            return from.map { language.format("translate.working_from", fallback: "Translating from %1$@…", $0) }
                ?? language.text("translate.working", fallback: "Translating…")
        case .done:
            return from.map { language.format("translate.done_from", fallback: "Translated from %1$@", $0) }
                ?? language.text("translate.done", fallback: "Translated")
        case .failed(let message):
            switch mark.issue {
            case .unidentified:
                return language.text("translate.error.unidentified", fallback: "Search couldn't tell which language this page is in")
            case .needsMac15:
                return language.text("translate.error.mac15", fallback: "Translate Page needs macOS 15 or later")
            case .needsWindow:
                return language.text("translate.error.window", fallback: "Translate Page needs the tab in a window")
            case .already(let code):
                return language.format("translate.error.already", fallback: "This page is already in %1$@", PageTranslator.displayName(code))
            case .unsupported(let source, let target):
                let sourceName = source.map(PageTranslator.displayName) ?? language.text("translate.this_language", fallback: "this page's language")
                return language.format("translate.error.unsupported", fallback: "%1$@ to %2$@ can't be translated on this Mac", sourceName, PageTranslator.displayName(target))
            case .download(let source):
                let sourceName = source.map(PageTranslator.displayName) ?? language.text("translate.this_language", fallback: "this page's language")
                return language.format("translate.error.download", fallback: "%1$@ wasn't translated. The language may still need to be downloaded, in System Settings › General › Language & Region › Translation Languages", sourceName)
            case .missingKey(let engineName):
                return language.format("translate.error.missing_key", fallback: "Add an API key for %1$@ in Settings › Browsing › Pages", engineName)
            case .invalidEndpoint:
                return language.text("translate.error.invalid_endpoint", fallback: "The translation server address must use HTTPS or localhost")
            case .engineFailed(let detail):
                return detail.isEmpty ? message : detail
            case nil:
                return message
            }
        }
    }

    private var footerText: String {
        let engine = tab.translator?.options.engine ?? prefs.translateEngine
        switch engine {
        case .apple:
            return language.text("ui.translated_on_this_mac_nothing_is_sent_anywhere",
                                 fallback: "Translated on this Mac. Nothing is sent anywhere.")
        case .ollama, .lmStudio:
            let model = (tab.translator?.options.effectiveModel ?? TranslateOptions.current(prefs: prefs).effectiveModel)
            return language.format("translate.footer.local_ai",
                                   fallback: "Translated locally with %1$@ · %2$@",
                                   engine.localizedTitle, model)
        case .deepL:
            return language.format("translate.footer.remote_engine",
                                   fallback: "Translated via %1$@",
                                   engine.localizedTitle)
        default:
            let model = (tab.translator?.options.effectiveModel ?? TranslateOptions.current(prefs: prefs).effectiveModel)
            return language.format("translate.footer.remote_ai",
                                   fallback: "Translated via %1$@ · %2$@",
                                   engine.localizedTitle, model)
        }
    }

    var body: some View {
        let mark = tab.translation ?? TranslationMark(from: nil, to: PageTranslator.code(PageTranslator.preferredTarget), phase: .done)
        let currentMode = tab.translator?.options.mode ?? prefs.translateDisplayMode
        let currentStyle = tab.translator?.options.style ?? prefs.translateBilingualStyle
        let currentScope = tab.translator?.options.scope ?? prefs.translateScope
        VStack(alignment: .leading, spacing: 0) {
            // Header: status + target language quick picker
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(TranslateMenu.heading(mark))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(mark.failed ? Palette.unsafe : Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if !mark.failed {
                    Menu {
                        ForEach(quickLanguages, id: \.self) { code in
                            Button {
                                if !tab.shy { prefs.translateTarget = code }
                                PageTranslator.start(tab, to: Locale.Language(identifier: code))
                            } label: {
                                if code == mark.to {
                                    Label(PageTranslator.displayName(code), systemImage: "checkmark")
                                } else {
                                    Text(PageTranslator.displayName(code))
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text("→ \(PageTranslator.displayName(mark.to))")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Palette.ink)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 8))
                                .foregroundStyle(Palette.muted)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Palette.wash, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 11)
            .padding(.bottom, mark.phase == .working ? 6 : 8)

            // Progress bar while translating
            if mark.phase == .working {
                let progress = tab.translationProgress
                let ratio = progress.total > 0 ? min(1, max(0.08, Double(progress.done) / Double(progress.total))) : 0.15
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Palette.hairline)
                        Capsule().fill(Palette.ink.opacity(0.65))
                            .frame(width: geo.size.width * ratio)
                            .animation(Motion.quick, value: ratio)
                    }
                }
                .frame(height: 2.5)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)
            }

            if mark.failed {
                Divider().overlay(Palette.hairline)
                VStack(spacing: 1) {
                    Item(symbol: "arrow.clockwise", title: language.text("translate.retry", fallback: "Try Again")) {
                        PageTranslator.start(tab)
                    }
                }
                .padding(6)
            } else {
                Divider().overlay(Palette.hairline)

                // Display Mode + Bilingual Style + Scope controls
                VStack(alignment: .leading, spacing: 8) {
                    // Bilingual vs Translation Only
                    HStack(spacing: 4) {
                        ForEach(TranslateDisplayMode.allCases) { mode in
                            let selected = currentMode == mode
                            Button {
                                if tab.shy {
                                    tab.translator?.applyLivePreferences(mode: mode)
                                } else {
                                    // `didSet` calls `PageTranslator.syncOpenTabs()` once for all tabs.
                                    prefs.translateDisplayMode = mode
                                }
                            } label: {
                                Text(mode.localizedTitle)
                                    .font(.system(size: 11.5, weight: selected ? .medium : .regular))
                                    .foregroundStyle(selected ? Palette.ink : Palette.muted)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(selected ? Palette.wash : .clear)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(2)
                    .background(Palette.hover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    // Bilingual visual style row
                    if currentMode == .bilingual {
                        HStack(spacing: 6) {
                            Text(language.text("translate.popover.style", fallback: "Style"))
                                .font(.system(size: 11))
                                .foregroundStyle(Palette.muted)
                            Spacer(minLength: 0)
                            Menu {
                                ForEach(TranslateBilingualStyle.allCases) { style in
                                    Button {
                                        if tab.shy {
                                            tab.translator?.applyLivePreferences(style: style)
                                        } else {
                                            prefs.translateBilingualStyle = style
                                        }
                                    } label: {
                                        if style == currentStyle {
                                            Label(style.localizedTitle, systemImage: "checkmark")
                                        } else {
                                            Text(style.localizedTitle)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Text(currentStyle.localizedTitle)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(Palette.ink)
                                    Image(systemName: "chevron.up.chevron.down")
                                        .font(.system(size: 8.5))
                                        .foregroundStyle(Palette.muted)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3.5)
                                .background(Palette.wash, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    }

                    // Scope: Main Content vs Full Page
                    HStack(spacing: 6) {
                        Text(language.text("translate.popover.scope", fallback: "Area"))
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.muted)
                        Spacer(minLength: 0)
                        HStack(spacing: 2) {
                            ForEach(TranslateScope.allCases) { scope in
                                let selected = currentScope == scope
                                Button {
                                    if tab.shy {
                                        tab.translator?.applyLivePreferences(scope: scope)
                                    } else {
                                        prefs.translateScope = scope
                                    }
                                } label: {
                                    Text(scope.localizedTitle)
                                        .font(.system(size: 10.5, weight: selected ? .medium : .regular))
                                        .foregroundStyle(selected ? Palette.ink : Palette.muted)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(
                                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                                .fill(selected ? Palette.wash : .clear)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2)
                        .background(Palette.hover, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)

                Divider().overlay(Palette.hairline)

                // Actions: Show Original, Always Translate Language, Per-Site Rules
                VStack(spacing: 1) {
                    Item(symbol: "arrow.uturn.backward", title: language.text("context.show_original", fallback: "Show Original")) {
                        tab.translator?.end(restore: true)
                        done()
                    }
                    if let from = mark.from {
                        let on = tab.alwaysTranslates(from)
                        Item(symbol: on ? "checkmark" : "circle.dashed",
                             title: tab.shy
                                ? language.format("translate.in_tab", fallback: "Translate %1$@ in This Tab", PageTranslator.displayName(from))
                                : language.format("translate.always_menu", fallback: "Always Translate %1$@", PageTranslator.displayName(from))) {
                            tab.setAlwaysTranslates(from, !on)
                        }
                        .help(tab.shy
                              ? language.text("translate.private_hint", fallback: "Only until this private tab closes")
                              : language.text("translate.settings_hint", fallback: "Settings › Browsing › Pages lists the languages always translated"))
                    }
                    if let host = tab.translateHost {
                        let alwaysSite = tab.alwaysTranslatesSite(host)
                        Item(symbol: alwaysSite ? "checkmark.circle" : "globe",
                             title: language.format("translate.site.always", fallback: "Always Translate %1$@", host)) {
                            tab.setAlwaysTranslatesSite(host, !alwaysSite)
                        }
                        let neverSite = tab.neverTranslatesSite(host)
                        Item(symbol: neverSite ? "nosign" : "hand.raised",
                             title: language.format("translate.site.never", fallback: "Never Translate %1$@", host)) {
                            tab.setNeverTranslatesSite(host, !neverSite)
                            if !neverSite {
                                tab.translator?.end(restore: true)
                                done()
                            }
                        }
                    }
                }
                .padding(6)

                Divider().overlay(Palette.hairline)

                // Footer: honest privacy/engine summary
                Text(footerText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.faint)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
        }
        .frame(width: 296, alignment: .leading)
        .popoverGround()
        .task(id: prefs.translateEngine) {
            let appleSupported = await PageTranslator.supportedCodes()
            quickLanguages = TranslateLanguages.merged(for: prefs.translateEngine, appleSupported: appleSupported)
        }
    }

    private struct Item: View {
        let symbol: String
        let title: String
        let act: () -> Void
        @State private var hovering = false

        var body: some View {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 11)).foregroundStyle(Palette.muted).frame(width: 14)
                Text(title).font(.system(size: 12.5)).foregroundStyle(Palette.ink).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(hovering ? Palette.wash : .clear))
            .contentShape(Rectangle())
            .onTapGesture(perform: act)
            .onHover { hovering = $0 }
        }
    }
}

// MARK: - Settings controls

/// Lists always-translated languages and per-site Always/Never rules under Settings › Browsing › Pages.
struct AutomaticTranslationControl: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences
    @State private var languages: [String] = []

    var body: some View {
        HStack(spacing: 10) {
            if prefs.automaticTranslation {
                Menu {
                    ForEach(languages, id: \.self) { code in
                        Toggle(PageTranslator.displayName(code), isOn: Binding(
                            get: { prefs.translateAlways.contains(code) },
                            set: { on in
                                if on { prefs.translateAlways.insert(code) }
                                else { prefs.translateAlways.remove(code) }
                            }
                        ))
                    }
                } label: {
                    Text(prefs.translateAlways.isEmpty ? language.text("translate.choose_languages", fallback: "Choose Languages…") : language.format("translate.languages_count", fallback: "Languages (%ld)", prefs.translateAlways.count))
                }
                .fixedSize()
                .disabled(languages.isEmpty)
                .task(id: prefs.translateEngine) {
                    languages = TranslateLanguages.merged(for: prefs.translateEngine, appleSupported: await PageTranslator.supportedCodes())
                }
            }
            Switch(on: $prefs.automaticTranslation)
        }
    }
}

struct TranslateLanguageList: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences

    var body: some View {
        ForEach(prefs.automaticTranslation ? prefs.translateAlways.sorted() : [], id: \.self) { code in
            Rule()
            Line(language.format("translate.always", fallback: "Always translate %1$@", PageTranslator.displayName(code)),
                 language.format("translate.always_detail", fallback: "Pages in %1$@ are translated as they open", PageTranslator.displayName(code))) {
                Pill("ui.remove") { prefs.translateAlways.remove(code) }
            }
        }
        ForEach(prefs.translateAlwaysSites.sorted(), id: \.self) { host in
            Rule()
            Line(language.format("translate.site.always", fallback: "Always Translate %1$@", host),
                 language.text("translate.site.always_detail", fallback: "Pages on this site are translated as they open")) {
                Pill("ui.remove") { prefs.translateAlwaysSites.remove(host) }
            }
        }
        ForEach(prefs.translateNeverSites.sorted(), id: \.self) { host in
            Rule()
            Line(language.format("translate.site.never", fallback: "Never Translate %1$@", host),
                 language.text("translate.site.never_detail", fallback: "Auto-translation skips this site")) {
                Pill("ui.remove") { prefs.translateNeverSites.remove(host) }
            }
        }
    }
}

/// Load Apple's current language list only when this settings control appears.
struct TranslateTargetPicker: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences
    @State private var languages: [String] = TranslateLanguages.common

    var body: some View {
        Picker(selection: $prefs.translateTarget) {
            Text("ui.system_default", bundle: Language.resources).tag("")
            if !prefs.translateTarget.isEmpty && !languages.contains(prefs.translateTarget) {
                Text(PageTranslator.displayName(prefs.translateTarget)).tag(prefs.translateTarget)
            }
            ForEach(languages, id: \.self) { code in
                Text(PageTranslator.displayName(code)).tag(code)
            }
        } label: { Text("ui.translation_language", bundle: Language.resources) }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
        .task(id: prefs.translateEngine) {
            let appleSupported = await PageTranslator.supportedCodes()
            languages = TranslateLanguages.merged(for: prefs.translateEngine, appleSupported: appleSupported)
        }
    }
}

struct TranslateStylePicker: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences

    var body: some View {
        Picker(selection: $prefs.translateBilingualStyle) {
            ForEach(TranslateBilingualStyle.allCases) { style in
                Text(style.localizedTitle).tag(style)
            }
        } label: { Text("translate.popover.style", bundle: Language.resources) }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }
}

struct TranslateHoverPicker: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences

    var body: some View {
        Picker(selection: $prefs.translateHoverTrigger) {
            ForEach(TranslateHoverTrigger.allCases) { trigger in
                Text(trigger.localizedTitle).tag(trigger)
            }
        } label: { Text("settings.translate.hoverTrigger.title", bundle: Language.resources) }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }
}

struct TranslateEnginePicker: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences

    var body: some View {
        Picker(selection: $prefs.translateEngine) {
            ForEach(TranslateEngine.allCases) { engine in
                Text(engine.localizedTitle).tag(engine)
            }
        } label: { Text("settings.translate.engine.title", bundle: Language.resources) }
        .labelsHidden()
        .pickerStyle(.menu)
        .fixedSize()
    }
}

/// Optional engine configuration (API key in Keychain, model, endpoint, tone,
/// glossary, connection test) — shown under Translation only when a non-Apple
/// engine is selected.
struct TranslateEngineConfigCard: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences

    @State private var keyInput = ""
    @State private var keyHint: String? = nil
    @State private var keyNote: String? = nil
    @State private var testing = false
    @State private var testStatus: String? = nil

    var body: some View {
        let engine = prefs.translateEngine
        VStack(alignment: .leading, spacing: 10) {
            if engine.supportsCustomEndpoint {
                VStack(alignment: .leading, spacing: 4) {
                    Text(language.text("translate.settings.endpoint", fallback: "Server address"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.muted)
                    TextField(engine.defaultBaseURLString, text: Binding(
                        get: { prefs.translateEndpoint(for: engine) },
                        set: { prefs.setTranslateEndpoint($0, for: engine) }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                }
            }
            if engine.isLLM {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(language.text("translate.settings.model", fallback: "Model"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Palette.muted)
                        TextField(engine.defaultModel, text: Binding(
                            get: { prefs.translateModel(for: engine) },
                            set: { prefs.setTranslateModel($0, for: engine) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(language.text("translate.settings.tone", fallback: "Tone"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Palette.muted)
                        Picker(selection: $prefs.translateTone) {
                            ForEach(TranslateTone.allCases) { tone in
                                Text(tone.localizedTitle).tag(tone)
                            }
                        } label: { EmptyView() }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                    }
                }
            }
            if engine != .apple && !engine.isLocal || engine == .customOpenAI {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(language.text("translate.settings.api_key", fallback: "API key"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(Palette.muted)
                        if let hint = keyHint {
                            Text(hint)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Palette.safe)
                        }
                        Spacer(minLength: 0)
                        if keyHint != nil {
                            Button(language.text("ui.remove", fallback: "Remove")) {
                                TranslateKeys.forget(engine)
                                keyHint = nil
                                keyNote = nil
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.muted)
                        }
                    }
                    HStack(spacing: 6) {
                        SecureField(language.text("translate.settings.api_key_placeholder", fallback: "Paste key (saved securely on this Mac)"),
                                    text: $keyInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12))
                        Pill("ui.save") {
                            let saved = TranslateKeys.save(keyInput, for: engine)
                            if saved == .kept {
                                keyInput = ""
                                keyHint = TranslateKeys.hint(for: engine)
                                keyNote = nil
                            } else {
                                keyNote = language.text("translate.settings.key_save_failed", fallback: "Couldn't store key on this copy of Search.")
                            }
                        }
                        .disabled(keyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let keyNote {
                        Text(keyNote)
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.unsafe)
                    }
                }
            }
            if engine.isLLM {
                VStack(alignment: .leading, spacing: 4) {
                    Text(language.text("translate.settings.glossary", fallback: "Terminology glossary (one per line, e.g. WebKit=WebKit)"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.muted)
                    TextEditor(text: $prefs.translateGlossary)
                        .font(.system(size: 11.5, design: .monospaced))
                        .frame(height: 54)
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Palette.hairline, lineWidth: 1))
                }
            }
            HStack(spacing: 8) {
                Pill(testing ? "translate.settings.testing" : "translate.settings.test") {
                    runTest(engine: engine)
                }
                .disabled(testing)
                if let testStatus {
                    Text(testStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.muted)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .onAppear { refreshKeyHint(for: engine) }
        .onChange(of: prefs.translateEngine) { _, next in
            keyInput = ""
            keyNote = nil
            testStatus = nil
            refreshKeyHint(for: next)
        }
    }

    private func refreshKeyHint(for engine: TranslateEngine) {
        keyHint = TranslateKeys.hint(for: engine)
    }

    private func runTest(engine: TranslateEngine) {
        testing = true
        testStatus = nil
        let opts = TranslateOptions.current(prefs: prefs)
        let apiKey = TranslateKeys.key(for: engine)
        let targetCode = PageTranslator.code(PageTranslator.preferredTarget)
        Task { @MainActor in
            defer { testing = false }
            do {
                let sample = try await TranslateClient.shared.testConnection(options: opts, apiKey: apiKey, targetCode: targetCode)
                testStatus = language.format("translate.settings.test_ok", fallback: "Connected: %1$@", sample)
            } catch {
                testStatus = error.localizedDescription
            }
        }
    }
}
