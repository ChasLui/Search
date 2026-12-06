import SwiftUI

struct ShieldSettings: View {
    @ObservedObject private var language = Language.shared
    @ObservedObject private var shield = Shield.shared
    @ObservedObject private var custom = CustomFilters.shared
    @State private var site = ""
    @State private var listURL = ""
    @State private var draft = ""

    private var newSite: String? {
        Shield.normalizedHost(site).flatMap { shield.paused.contains($0) ? nil : $0 }
    }

    private var newList: URL? {
        CustomFilters.subscriptionURL(listURL).flatMap { custom.lists.contains($0.absoluteString) ? nil : $0 }
    }

    var body: some View {
        Rule()
        Line(language.text("shield.sites_off.title", fallback: "Sites it's off for"),
             language.text("shield.sites_off.detail", fallback: "Includes subdomains. Open pages change when reloaded.")) {
            HStack(spacing: 8) {
                TextField(language.text("shield.site_field", fallback: "Site"), text: $site, prompt: Text(verbatim: "example.com"))
                    .frame(maxWidth: 145)
                    .onSubmit(addSite)
                Pill("ui.add", action: addSite)
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(newSite == nil)
            }
        }
        ForEach(shield.paused.sorted(), id: \.self) { host in
            Rule()
            Line(host) {
                Pill("ui.remove") { shield.pause(host, false) }
                    .accessibilityLabel(language.format("shield.remove_site_accessibility", fallback: "Remove %1$@ from sites Shield is off for", host))
            }
        }
        Rule()
        Line(language.text("shield.custom_filters.title", fallback: "Use my own filters"),
             language.text("shield.custom_filters.detail", fallback: "Add rules and filter lists in uBlock Origin or Adblock Plus syntax.")) {
            Switch(on: Binding(get: { custom.enabled }, set: custom.setEnabled))
                .accessibilityLabel(language.text("shield.custom_filters.title", fallback: "Use my own filters"))
        }
        if custom.enabled {
            customSettings
        }
    }

    private var customSettings: some View {
        Group {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(language.text("shield.my_filters", fallback: "My filters")).font(.system(size: 13)).foregroundStyle(Palette.ink)
                    Spacer()
                    Pill("ui.save") { custom.save(draft) }.disabled(draft == custom.myFilters)
                }
                TextEditor(text: $draft)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(height: 100)
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Palette.hairline))
                    .accessibilityLabel(language.text("shield.my_filters", fallback: "My filters"))
                Text(language.text("shield.my_filters.help", fallback: "Enter one filter per line. Exceptions apply to custom filters only. Use Sites it's off for to turn off all Shield blocking for a site."))
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .onAppear { draft = custom.myFilters }
            .onChange(of: custom.myFilters) { old, new in
                if draft == old { draft = new }
            }
            Rule()
            Line(language.text("shield.subscriptions.title", fallback: "Filter subscriptions"),
                 language.text("shield.subscriptions.detail", fallback: "Add an HTTPS filter list URL.")) {
                HStack(spacing: 8) {
                    TextField(language.text("shield.subscriptions.url_field", fallback: "Filter list URL"), text: $listURL, prompt: Text(verbatim: "https://example.com/filters.txt"))
                        .frame(maxWidth: 160)
                        .onSubmit(addList)
                    Pill("ui.add", action: addList)
                        .fixedSize(horizontal: true, vertical: false)
                        .disabled(newList == nil)
                }
            }
            ForEach(custom.lists, id: \.self) { list in
                Rule()
                Line(list, listStatus(list)) {
                    Pill("ui.remove") { custom.remove(list) }
                        .accessibilityLabel(language.format("shield.subscriptions.remove_accessibility", fallback: "Remove subscription %1$@", list))
                }
            }
            Rule()
            Line(language.format("shield.custom_filters.rule_summary", fallback: "%1$@, %2$@",
                                 language.count("count.shield_rules", custom.ruleCount),
                                 language.count("count.shield_skipped", custom.skippedCount)),
                 custom.trouble ?? (custom.refreshing
                    ? language.text("shield.subscriptions.updating", fallback: "Updating subscriptions…")
                    : (custom.compiling
                        ? language.text("shield.custom_filters.preparing", fallback: "Preparing filters, this can take a few minutes…")
                        : nil))) {
                Pill(language.text("shield.subscriptions.update_now", fallback: "Update now")) { custom.updateNow() }
                    .disabled(custom.lists.isEmpty || custom.refreshing)
            }
        }
    }

    private func addSite() {
        guard let host = newSite else { return }
        shield.pause(host, true)
        site = ""
    }

    private func addList() {
        guard let url = newList else { return }
        custom.add(url)
        listURL = ""
    }

    private func listStatus(_ list: String) -> String? {
        let date = custom.lastUpdated[list]?.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(language.locale))
        if let trouble = custom.listTrouble[list] {
            if let date {
                return language.format("shield.subscriptions.trouble_updated", fallback: "%1$@. Last updated %2$@", trouble, date)
            }
            return trouble
        }
        return date.map { language.format("shield.subscriptions.last_updated", fallback: "Last updated %1$@", $0) }
    }
}
