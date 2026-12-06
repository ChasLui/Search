import AppKit
import SwiftUI

// What you see of saved cards and addresses (Cards.swift): the question
// after a form with a card went out, and the list in Settings › Passwords,
// under Fill in your contact details, with Add, Edit and Remove. A number
// is never shown in the list, only its last four digits; Edit shows it
// once the Mac's owner has said yes.

/// "Save Visa •••• 1234 in Search?" at the foot of the window.
struct CardSaveOffer: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var browser: Browser
    let offer: Browser.CardOffer

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { question; actions }.fixedSize()
            VStack(alignment: .leading, spacing: 12) {
                question
                ViewThatFits(in: .horizontal) {
                    actions.fixedSize()
                    VStack(alignment: .leading, spacing: 10) { buttons }
                }
            }
        }
        .font(.system(size: 12))
        .buttonStyle(.plain)
        .padding(.leading, 16)
        .padding(.trailing, 12)
        .padding(.vertical, 9)
        .background(Palette.ground, in: RoundedRectangle(cornerRadius: 20))
        .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(Palette.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 20, y: 6)
    }

    private var question: some View {
        Text(CardKeeper.macHasPassword
             ? language.format("cards.offer.save_question",
                               fallback: "Save %1$@ · %2$@ in Search? The security code is never kept.",
                               offer.title, offer.secret.expiry.short)
             : language.format("cards.offer.needs_password",
                               fallback: "%1$@, then Search can keep %2$@.",
                               language.text("cards.needs_password", fallback: CardKeeper.needsPassword),
                               offer.title))
            .font(.system(size: 12.5))
            .foregroundStyle(Palette.ink)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var actions: some View { HStack(spacing: 12) { buttons } }

    @ViewBuilder
    private var buttons: some View {
        Button(language.text("ui.save", fallback: "Save")) { browser.keepCardOffer() }
            .foregroundStyle(Palette.ground)
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(Palette.ink, in: Capsule())
        Button(language.text("ui.not_now", fallback: "Not now")) { browser.dropCardOffer() }
            .foregroundStyle(Palette.muted)
        Button(language.text("ui.never_here", fallback: "Never here")) { browser.neverCardOffer() }
            .foregroundStyle(Palette.muted)
    }
}

/// Settings › Passwords, under Fill in your contact details, while Cards and
/// addresses saved in Search is on.
struct SavedCardsSettings: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject var browser: Browser
    @State private var cards: [SavedCard] = []
    @State private var places: [SavedAddress] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(cards) { card in
                Rule()
                SettingRow(icon: "creditcard", title: card.title, detail: cardDetail(card)) {
                    HStack(spacing: 8) {
                        Pill(language.text("ui.edit_ellipsis", fallback: "Edit…")) { edit(card) }
                        Pill("ui.remove") { remove(card) }
                    }
                }
            }
            ForEach(places) { place in
                Rule()
                SettingRow(icon: "house", title: place.name.isEmpty ? place.oneLine : place.name,
                           detail: place.name.isEmpty ? language.text("cards.saved_address", fallback: "Saved address") : place.oneLine) {
                    HStack(spacing: 8) {
                        Pill(language.text("ui.edit_ellipsis", fallback: "Edit…")) { edit(place) }
                        Pill("ui.remove") { remove(place) }
                    }
                }
            }
            Rule()
            SettingRow(icon: "plus.circle",
                       title: language.text("cards.add_row.title", fallback: "Add a card or an address"),
                       detail: language.text("cards.add_row.detail", fallback: "Kept in this Mac's keychain only. A card's security code is never kept"),
                       more: language.text("cards.add_row.more", fallback: "A card's number, name and expiry stay in this Mac's keychain, never synced. Filling one asks for Touch ID or your Mac's password (a yes holds a minute for that site), and only the card's own boxes get it: the page, a frame of the same site, or a known payment service's frame such as Stripe's. Never in private tabs, never by an agent or a script. After a payment, Search offers to save the card you typed; it never saves one by itself.")) {
                HStack(spacing: 8) {
                    Pill(language.text("cards.add_card_button", fallback: "Add Card…")) { addCard() }
                    Pill(language.text("cards.add_address_button", fallback: "Add Address…")) { addAddress() }
                }
            }
            if !CardKeeper.never.isEmpty {
                Rule()
                SettingRow(icon: "hand.raised.slash",
                           title: language.text("cards.never_sites.title", fallback: "Sites never asked to save a card"),
                           detail: language.count("count.sites", CardKeeper.never.count)) {
                    Pill("ui.forget") {
                        CardKeeper.never = []
                        reload()
                    }
                }
            }
        }
        .onAppear(perform: reload)
        .onChange(of: browser.cardsChanged) { _, _ in reload() }
    }

    private func cardDetail(_ card: SavedCard) -> String {
        let when = card.expiry.expired()
            ? language.format("cards.expired_on", fallback: "Expired %1$@", card.expiry.short)
            : language.format("cards.expires_on", fallback: "Expires %1$@", card.expiry.short)
        return card.nickname.isEmpty
            ? when
            : language.format("cards.detail_with_nickname", fallback: "%1$@ · %2$@", card.nickname, when)
    }

    private func reload() {
        cards = CardKeeper.shelf.cards()
        places = CardKeeper.shelf.addresses()
    }

    private func addCard() {
        guard CardKeeper.macHasPassword else {
            browser.announce(CardKeeper.needsPassword, localizedKey: "cards.needs_password")
            return
        }
        CardEditor.card(title: language.text("cards.editor.add_card_title", fallback: "Add a Card"),
                        confirm: language.text("ui.add", fallback: "Add"), initial: nil) { secret, nickname in
            guard CardKeeper.shelf.keep(secret, nickname: nickname, replacing: nil) != nil else {
                browser.announce("The keychain refused it", localizedKey: "announcement.keychain_refused")
                return
            }
            browser.cardsChanged &+= 1
        }
    }

    /// The number is shown only once the Mac's owner has said yes.
    private func edit(_ card: SavedCard) {
        CardProof.ask("settings", reason: language.format("cards.proof.show_card", fallback: "show your %1$@", card.title)) { context in
            guard let context, let secret = CardKeeper.shelf.secret(of: card.id, context: context) else { return }
            CardEditor.card(title: language.format("cards.editor.edit_card_title", fallback: "Edit %1$@", card.title),
                            confirm: language.text("ui.save", fallback: "Save"), initial: (secret, card.nickname)) { changed, nickname in
                guard CardKeeper.shelf.keep(changed, nickname: nickname, replacing: card.id) != nil else {
                    browser.announce("The keychain refused it", localizedKey: "announcement.keychain_refused")
                    return
                }
                browser.cardsChanged &+= 1
            }
        }
    }

    private func remove(_ card: SavedCard) {
        Ask.sure(Language.shared.format("cards.remove_card.title", fallback: "Remove %1$@?", card.title),
                 detail: Language.shared.text("cards.remove_card.detail", fallback: "It's taken out of this Mac's keychain."),
                 confirm: "ui.remove") {
            CardKeeper.shelf.remove(card: card.id)
            browser.cardsChanged &+= 1
        }
    }

    private func addAddress() {
        CardEditor.address(title: language.text("cards.editor.add_address_title", fallback: "Add an Address"),
                           confirm: language.text("ui.add", fallback: "Add"), initial: SavedAddress()) { place in
            guard CardKeeper.shelf.keep(place) else {
                browser.announce("The keychain refused it", localizedKey: "announcement.keychain_refused")
                return
            }
            browser.cardsChanged &+= 1
        }
    }

    private func edit(_ place: SavedAddress) {
        CardEditor.address(title: language.text("cards.editor.edit_address_title", fallback: "Edit Address"),
                           confirm: language.text("ui.save", fallback: "Save"), initial: place) { changed in
            guard CardKeeper.shelf.keep(changed) else {
                browser.announce("The keychain refused it", localizedKey: "announcement.keychain_refused")
                return
            }
            browser.cardsChanged &+= 1
        }
    }

    private func remove(_ place: SavedAddress) {
        Ask.sure(Language.shared.text("cards.remove_address.title", fallback: "Remove this address?"),
                 detail: place.oneLine, confirm: "ui.remove") {
            CardKeeper.shelf.remove(address: place.id)
            browser.cardsChanged &+= 1
        }
    }
}

/// The forms behind Add and Edit: an alert with a few boxes, asked again
/// with what was wrong until it is right or cancelled. Never in a test run,
/// which has no screen to put it on (bench `cards` adds them there).
@MainActor
enum CardEditor {
    private static func box(_ placeholder: String, _ value: String, width: CGFloat = 300) -> NSTextField {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        field.placeholderString = placeholder
        field.stringValue = value
        return field
    }

    private static func stack(_ rows: [(String, NSView)]) -> NSView {
        let grid = NSGridView(views: rows.map { label, view in
            let name = NSTextField(labelWithString: label)
            name.alignment = .right
            return [name, view]
        })
        grid.rowSpacing = 6
        grid.columnSpacing = 8
        grid.frame = NSRect(x: 0, y: 0, width: 420, height: CGFloat(rows.count) * 30)
        return grid
    }

    static func card(title: String, confirm: String, initial: (CardSecret, String)?, problem: String? = nil,
                     typed: [String]? = nil, then: @escaping (CardSecret, String) -> Void) {
        guard !Store.testing else { return }
        let language = Language.shared
        let number = box("1234 5678 9012 3456", typed?[0] ?? initial?.0.number ?? "")
        let expiry = box(language.text("cards.editor.expiry_placeholder", fallback: "MM/YY"), typed?[1] ?? initial?.0.expiry.short ?? "", width: 90)
        let holder = box(language.text("cards.editor.holder_placeholder", fallback: "As written on the card"), typed?[2] ?? initial?.0.holder ?? "")
        let nickname = box(language.text("cards.editor.nickname_placeholder", fallback: "Optional, such as Work"), typed?[3] ?? initial?.1 ?? "")
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = problem ?? language.text("cards.editor.card_info", fallback: "Kept in this Mac's keychain only. The security code on the back is never kept: you type it each time.")
        alert.accessoryView = stack([
            (language.text("cards.editor.card_number", fallback: "Card number"), number),
            (language.text("cards.editor.expires", fallback: "Expires"), expiry),
            (language.text("cards.editor.name_on_card", fallback: "Name on card"), holder),
            (language.text("cards.editor.nickname", fallback: "Nickname"), nickname),
        ])
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: language.text("ui.cancel", fallback: "Cancel"))
        alert.window.initialFirstResponder = number
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let values = [number.stringValue, expiry.stringValue, holder.stringValue, nickname.stringValue]
        func again(_ why: String) {
            card(title: title, confirm: confirm, initial: initial, problem: why, typed: values, then: then)
        }
        guard let digits = CardNumber.clean(values[0]), CardNumber.valid(digits) else {
            again(language.text("cards.editor.invalid_number", fallback: "That card number doesn't look right. Check its digits."))
            return
        }
        guard let when = CardExpiry.parse(values[1]) else {
            again(language.text("cards.editor.invalid_expiry", fallback: "Write the expiry as on the card, such as 08/29."))
            return
        }
        let name = values[2].trimmingCharacters(in: .whitespacesAndNewlines)
        then(CardSecret(number: digits, holder: String(name.prefix(80)), expiry: when),
             String(values[3].trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)))
    }

    static func address(title: String, confirm: String, initial: SavedAddress, then: @escaping (SavedAddress) -> Void) {
        guard !Store.testing else { return }
        let language = Language.shared
        let optional = language.text("cards.editor.optional_placeholder", fallback: "Optional")
        let lines = initial.street.components(separatedBy: .newlines)
        let name = box(language.text("cards.editor.full_name_placeholder", fallback: "Full name"), initial.name)
        let company = box(optional, initial.organization)
        let line1 = box(language.text("cards.editor.street_placeholder", fallback: "Street and number"), lines.first ?? "")
        let line2 = box(language.text("cards.editor.apt_placeholder", fallback: "Apartment, floor (optional)"), lines.dropFirst().joined(separator: ", "))
        let city = box(language.text("cards.editor.city_placeholder", fallback: "City"), initial.city)
        let region = box(language.text("cards.editor.region_placeholder", fallback: "State, region (optional)"), initial.region)
        let zip = box(language.text("cards.editor.postal_code_placeholder", fallback: "Postal code"), initial.postalCode, width: 120)
        let country = box(language.text("cards.editor.country_placeholder", fallback: "FR, US, GB…"), initial.country, width: 70)
        let email = box(optional, initial.email)
        let phone = box(optional, initial.phone)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = language.text("cards.editor.address_info", fallback: "Kept in this Mac's keychain only, offered under address boxes beside your card in Contacts.")
        alert.accessoryView = stack([
            (language.text("dialog.name", fallback: "Name"), name),
            (language.text("cards.editor.company", fallback: "Company"), company),
            (language.text("address.accessibility", fallback: "Address"), line1),
            ("", line2),
            (language.text("cards.editor.city", fallback: "City"), city),
            (language.text("cards.editor.region", fallback: "Region"), region),
            (language.text("cards.editor.postal_code", fallback: "Postal code"), zip),
            (language.text("cards.editor.country", fallback: "Country"), country),
            (language.text("cards.editor.email", fallback: "Email"), email),
            (language.text("cards.editor.phone", fallback: "Phone"), phone),
        ])
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: language.text("ui.cancel", fallback: "Cancel"))
        alert.window.initialFirstResponder = name
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        func clean(_ field: NSTextField) -> String { String(field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200)) }
        var place = initial
        place.name = clean(name)
        place.organization = clean(company)
        place.street = [clean(line1), clean(line2)].filter { !$0.isEmpty }.joined(separator: "\n")
        place.city = clean(city)
        place.region = clean(region)
        place.postalCode = clean(zip)
        place.country = String(clean(country).uppercased().prefix(2))
        place.countryName = SavedAddress.countryName(place.country)
        place.email = clean(email)
        place.phone = clean(phone)
        guard !place.isEmpty else { return }
        then(place)
    }
}
