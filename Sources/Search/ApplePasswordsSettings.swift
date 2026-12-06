import SwiftUI

/// Settings › Passwords: the switch for the Mac's Passwords app, and, once
/// on, the pairing — Connect…, the code your Mac shows typed in here, and
/// Disconnect. The code is typed into Search, never into a page.
struct ApplePasswordsCard: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var prefs: Preferences
    /// Under Settings' own row for the switch: only the pairing, once on.
    var bare = false
    @ObservedObject private var apple = ApplePasswords.shared
    @State private var code = ""
    @FocusState private var typing: Bool

    var body: some View {
        Group {
            if bare {
                if prefs.applePasswords {
                    Rule()
                    pairing
                }
            } else {
                Card {
                    Line("ui.passwords_from_apple_s_passwords_app",
                         "ui.accounts_and_verification_codes_saved_in_the_passwords_", localizedTitle: true, localizedDetail: true) {
                        Switch(on: $prefs.applePasswords)
                    }
                    if prefs.applePasswords {
                        Rule()
                        pairing
                    }
                }
            }
        }
        .onChange(of: apple.state) { _, state in
            code = ""
            if state == .code { typing = true }
        }
    }

    @ViewBuilder private var pairing: some View {
        switch apple.state {
        case .idle, .starting:
            // One row for both, its button kept and only greyed while
            // starting: a start that fails at once leaves it as it was (idea 781).
            if apple.refused {
                Line(apple.trouble ?? "Not connected", "ui.macos_stops_apple_helper", localizedTitle: true, localizedDetail: true) { EmptyView() }
            } else {
                Line(ApplePasswords.title(state: apple.state, trouble: apple.trouble, connecting: apple.connecting),
                     prefs.appleStaysConnected
                        ? language.text("apple_passwords.connect.stays_detail", fallback: "Your Mac shows a code, and you type it here. Once, and again after a restart of your Mac, and only when you first want an account: under a sign-in box, Connect Apple Passwords… asks for it there.")
                        : language.text("ui.your_mac_shows_a_code_and_you_type_it_here_once_per_lau", fallback: "Your Mac shows a code, and you type it here. Once per launch of Search, and only when you first want an account: under a sign-in box, Connect Apple Passwords… asks for it there."),
                     localizedTitle: true) {
                    Pill("ui.connect") { Task { await apple.connect() } }
                        .disabled(apple.state == .starting)
                }
            }
        case .code, .checking:
            Line("ui.enter_the_code_your_mac_shows", apple.state == .checking ? "Checking…" : "Six digits, from the Passwords window", localizedTitle: true, localizedDetail: true) {
                Pill("ui.cancel") { apple.disconnect() }
            }
            PairingCodeField(code: $code, checking: apple.state == .checking, focus: $typing, send: send)
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
        case .paired:
            Line("ui.connected",
                 apple.kept && prefs.appleStaysConnected
                    ? language.text("apple_passwords.connected.stays_detail", fallback: "Until you disconnect or restart your Mac. Accounts show under sign-in boxes, marked Apple Passwords; macOS may ask for Touch ID before one is filled.")
                    : language.text("ui.until_search_quits_accounts_show_under_sign_in_boxes_ma", fallback: "Until Search quits. Accounts show under sign-in boxes, marked Apple Passwords; macOS may ask for Touch ID before one is filled."),
                 localizedTitle: true) {
                Pill("ui.disconnect") { apple.disconnect() }
            }
        }
    }

    private func send() {
        guard code.count == 6, apple.state == .code else { return }
        let typed = code
        code = ""
        Task { await apple.enter(typed) }
    }
}

/// Connect Apple Passwords, from under a sign-in box: a small card of
/// Search's own where the list was, that takes the code your Mac shows and
/// goes once paired, the caret back in the box. Six digits are sent as soon
/// as they are typed. Esc or Cancel stops the helper, its window with it.
struct ApplePairingCard: View {
    @ObservedObject var browser: Browser
    @ObservedObject var apple: ApplePasswords
    let pairing: Browser.ApplePairing
    /// Where the card is, from its host's top-left: the host takes a click
    /// only there (PairingHost.card).
    var onFrame: ((CGRect) -> Void)? = nil
    @State private var code = ""
    @FocusState private var typing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "key.icloud")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Palette.ink)
                    .frame(width: 22, height: 22)
                    .background(Palette.wash, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(LocalizedStringKey(title), bundle: Language.resources)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Palette.ink)
                    Text(LocalizedStringKey(detail), bundle: Language.resources)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Palette.muted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            if apple.state == .code || apple.state == .checking {
                // Under the words, not the icon, as the Passwords window
                // sets its code under its own.
                PairingCodeField(code: $code, checking: apple.state == .checking, focus: $typing, send: send)
                    .padding(.leading, 30)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Pill("ui.cancel") { browser.endApplePairing(paired: false) }
                if !apple.refused, apple.state == .idle {
                    Pill("ui.try_again_042c86", filled: true) { Task { await apple.connect() } }
                }
            }
        }
        .padding(10)
        .frame(width: max(240, min(360, pairing.spot.width)), alignment: .leading)
        .background(Palette.ground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.14), radius: 22, y: 8)
        // Measured inside the offset, so where it is drawn, not laid out:
        // measured after it, the host took clicks at the page's corner and
        // a click on the card went to the page.
        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(FromTopLeft<ApplePairingCard>.space)) }) { onFrame?($0) }
        .offset(x: pairing.spot.minX, y: pairing.spot.maxY + 6)
        .onExitCommand { browser.endApplePairing(paired: false) }
        .onAppear { if apple.state == .code { typing = true } }
        .onChange(of: apple.state) { _, state in
            code = ""
            if state == .code { typing = true }
        }
    }

    private var title: String {
        switch apple.state {
        case .idle: return apple.trouble ?? "Not connected"
        case .starting: return apple.connecting ? "Connecting to Apple Passwords…" : apple.trouble ?? "Connecting to Apple Passwords…"
        case .code: return "Enter the code your Mac shows"
        case .checking: return "Checking…"
        case .paired: return "Connected"
        }
    }

    private var detail: String {
        switch apple.state {
        case .starting: return "Your Mac shows a six-digit code in a moment"
        case .code, .checking: return "Six digits, from the Passwords window. Once per launch of Search."
        default: return "Apple Passwords"
        }
    }

    private func send() {
        guard code.count == 6, apple.state == .code else { return }
        let typed = code
        code = ""
        Task { await apple.enter(typed) }
    }
}

/// The box the six-digit code goes in: as wide as the words above it, the
/// digits large and in two threes, as the Passwords window shows them, so
/// what is typed reads against what is shown at a glance. The digits are
/// drawn here, the places still to fill as faint zeros, with no caret; a
/// field nobody sees takes the keys, so only digits ever land and a click
/// anywhere on the box gives it the keys again. The sixth digit sends, a
/// moment after it shows.
struct PairingCodeField: View {
    @ObservedObject private var language = Language.shared
    @Binding var code: String
    var checking: Bool
    var focus: FocusState<Bool>.Binding
    var send: () -> Void
    /// What the unseen field holds: put back to the digits at once, so a
    /// letter never stays in it to be deleted later.
    @State private var typed = ""

    var body: some View {
        ZStack {
            TextField("", text: $typed)
                .textFieldStyle(.plain)
                .focused(focus)
                .disabled(checking)
                .onSubmit(send)
                .opacity(0)
                .accessibilityHidden(true)
            shown
                .font(.system(size: 24, design: .monospaced))
                .accessibilityHidden(true)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(Palette.wash, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            // With no caret, the edge says the box has the keys.
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(focus.wrappedValue && !checking ? 0.7 : 0), lineWidth: 1.5)
        )
        .opacity(checking ? 0.6 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .onTapGesture { if !checking { focus.wrappedValue = true } }
        .accessibilityElement()
        .accessibilityLabel(language.text("account.code", fallback: "Verification code"))
        .accessibilityValue(code.isEmpty ? language.text("apple_passwords.code_empty", fallback: "Empty") : code.map(String.init).joined(separator: " "))
        .onChange(of: typed) { _, now in
            let digits = String(now.filter { $0.isASCII && $0.isNumber }.prefix(6))
            if digits != now { typed = digits }
            if digits != code { code = digits }
        }
        .onChange(of: code) { _, digits in
            if typed != digits { typed = digits }
        }
        // The sixth digit is seen before the card goes: sent 200ms after it,
        // and not at all if it is taken back meanwhile (the task is
        // cancelled as the code changes).
        .task(id: code) {
            guard code.count == 6 else { return }
            try? await Task.sleep(for: .milliseconds(200))
            if !Task.isCancelled, code.count == 6 { send() }
        }
    }

    /// The typed digits in ink, the rest as faint zeros, a space after the third.
    private var shown: Text {
        let all = Array(code.prefix(6)) + Array(repeating: Character("0"), count: max(0, 6 - code.count))
        var ink = Text(""), faint = Text("")
        for (at, digit) in all.enumerated() {
            let piece = at == 3 ? " \(digit)" : String(digit)
            if at < code.count { ink = ink + Text(piece) } else { faint = faint + Text(piece) }
        }
        return ink.foregroundColor(Palette.ink) + faint.foregroundColor(Palette.faint)
    }
}
