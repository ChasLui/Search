import SwiftUI

// What the window shows of a coding agent (AgentControl). When one
// connects, the question, rising from the foot of the window with the
// page's own questions, in the window it asked in only. Never anything over
// the page after that: while it is allowed, the tab it is working in wears
// a dot on its icon's corner (AgentMark), moving with it from tab to tab and
// gone once it is idle; Stop is on a card at the foot of the column, drawn
// as "Update ready" is — or on a pill at the far end of the strip when the
// tabs are across the top — and in File › Stop Agent, all for as long as it
// is connected, and gone with it. Not on the tab's row, where it covered
// the title.
//
// Neither the question nor its buttons take the keys: Return never allows,
// and nothing an agent sends reaches these buttons, which only a click of
// yours presses: a press through Accessibility, with no mouse event in the
// window behind it, is ignored (AgentRules.isClick). Mouse events made up by
// another process trusted with Accessibility and input are out of scope.

struct AgentBar: View {
    @ObservedObject var browser: Browser
    @ObservedObject private var agents = AgentControl.shared

    var body: some View {
        Group {
            // Which window it asked in is the session's to say, once it has
            // said hello: watched there, not here. One question at a time.
            ForEach(agents.sessions) { session in
                AgentSessionBar(session: session, browser: browser)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(Motion.settle, value: agents.sessions.map(\.id))
    }
}

private struct AgentSessionBar: View {
    @ObservedObject var session: AgentSession
    let browser: Browser

    var body: some View {
        if session.browser === browser, session.consent.state == .asking {
            AgentQuestion(session: session)
        }
    }
}

/// Connected, in the chrome: a card at the foot of the column, drawn as
/// "Update ready" is (`.row`), a mark there when the column is icons only
/// (`.icon`), or a pill at the far end of the strip, as the update's
/// (`.door`). One for each agent allowed in the window, each with the Stop
/// for that agent alone.
struct AgentStatus: View {
    enum Style { case row, icon, door }
    @ObservedObject var browser: Browser
    let style: Style
    /// Between one agent's and the next's.
    var spacing: CGFloat = 2
    @ObservedObject private var agents = AgentControl.shared

    var body: some View {
        let shown = agents.shown(in: browser)
        if !shown.isEmpty {
            let faces = ForEach(shown) { AgentStatusFace(session: $0, style: style, prefs: browser.prefs) }
            if style == .door {
                HStack(spacing: spacing) { faces }
            } else {
                VStack(spacing: spacing) { faces }
            }
        }
    }

    /// The card's height in the column: a row's, and a line more for
    /// "Always allowed".
    static func cardHeight(row: CGFloat, auto: Bool) -> CGFloat { row + (auto ? 12 : 0) }
}

private struct AgentStatusFace: View {
    @ObservedObject var session: AgentSession
    let style: AgentStatus.Style
    @ObservedObject var prefs: Preferences
    @ObservedObject private var language = Language.shared
    @Environment(\.greys) private var greys
    @State private var hovering = false

    var body: some View {
        if session.consent.state == .allowed {
            switch style {
            case .icon:
                Button { AgentControl.shared.stopSession(session) } label: {
                    Image(systemName: "stop.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.muted)
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                        .background(ClickSpot { [session] in session.stopButton = $0 })
                }
                .buttonStyle(.plain)
                .shortcutHelp(language.format("agent.click_to_stop", fallback: "%1$@. Click to stop it.", AgentWords.short(session)), "file.stopAgent")
            case .row: card
            case .door: pill
            }
        }
    }

    /// Working: the accent colour; quiet, muted.
    private var mark: some View {
        Image(systemName: "cursorarrow.rays")
            .foregroundStyle(session.busy ? Color.accentColor : Palette.muted)
    }

    private var stop: some View {
        CardButton(title: language.text("ui.stop", fallback: "Stop"), act: { [session] in AgentControl.shared.stopSession(session) }) {
            ClickSpot { [session] in session.stopButton = $0 }
        }
        .shortcutHelp(language.text("ui.disconnect_it_its_tabs_stay_where_they_are", fallback: "Disconnect it. Its tabs stay where they are."), "file.stopAgent")
    }

    /// Let in without asking: always said, said out loud for a few seconds.
    private var always: some View {
        Text(language.text("agent.always_allowed", fallback: "Always allowed"))
            .font(.system(size: 10, weight: session.justAdmitted ? .medium : .regular))
            .foregroundStyle(session.justAdmitted ? Palette.ink : Palette.muted.opacity(0.8))
            .lineLimit(1)
    }

    /// The column's: its name alone, short enough for the narrowest column.
    private var card: some View {
        HStack(spacing: 8) {
            // The icon goes first when the column is too narrow for both:
            // the name is what must be read whole. Narrower still, as the
            // column goes down to Metrics.sideMin, the icon stands for it
            // alone rather than a cut name; the name is in the card's help.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    mark.font(.system(size: 12))
                    words
                }
                words
                mark.font(.system(size: 12))
            }
            Spacer(minLength: 0)
            stop
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: AgentStatus.cardHeight(row: prefs.sideRow, auto: session.auto))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(hovering ? greys.hover : .clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .onHover { hovering = $0 }
        .help(language.format("agent.banner_help", fallback: "%1$@. Stop disconnects it; its tabs stay.", AgentWords.short(session)))
        .animation(Motion.quick, value: hovering)
    }

    private var words: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(session.displayName)
                .truncationMode(.middle)
                .font(.system(size: prefs.sideTitle))
                .lineLimit(1)
                .foregroundStyle(hovering ? Palette.ink.opacity(0.7) : Palette.muted)
            if session.auto { always }
        }
    }

    /// The strip's: the update's pill, with Stop at its end.
    private var pill: some View {
        HStack(spacing: 4) {
            mark.font(.system(size: 10, weight: .medium))
            Text(session.displayName)
                .truncationMode(.middle)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(hovering ? Palette.ink : Palette.ink.opacity(0.75))
            if session.auto {
                Text("·").font(.system(size: 11)).foregroundStyle(Palette.muted)
                always
            }
            stop.padding(.leading, 2)
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .padding(.vertical, 2)
        .background(Palette.ground.opacity(hovering ? 1 : 0.6), in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.hairline, lineWidth: 1))
        .contentShape(Capsule())
        .fixedSize()
        .onHover { hovering = $0 }
        .help(language.format("agent.banner_help", fallback: "%1$@. Stop disconnects it; its tabs stay.", AgentWords.short(session)))
        .animation(Motion.quick, value: hovering)
    }
}

/// Subscribe only on agent tabs. After Stop the original hollow mark
/// remains, but the tab no longer belongs to a connected session.
struct AgentTabName: View {
    let tab: Tab
    let colour: Color
    @ObservedObject private var agents = AgentControl.shared

    var body: some View {
        if let session = agents.owner(of: tab) {
            let name = session.displayName
            Text(name)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .foregroundStyle(colour)
                .frame(maxWidth: 76)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 2)
                .padding(.horizontal, 5)
                .background(colour.opacity(0.09), in: Capsule())
                // The name is its own word; the program is macOS's.
                .help("\(name)\n\(session.program)")
                .accessibilityLabel("Agent \(name)")
        }
    }
}

/// On the icon's corner of an agent's tab, the row's layout never changing
/// for it: while the agent works there, a small dot in the accent colour;
/// otherwise, for as long as the tab is open, a fainter hollow ring, so a
/// tab an agent opened is always told from yours. Each ringed with the row's
/// ground so it reads on any icon.
struct AgentMark: View {
    @ObservedObject var tab: Tab

    var body: some View {
        if tab.agentWorking {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
                .padding(1.5)
                .background(Circle().fill(Palette.ground))
                .offset(x: 3, y: 3)
                .allowsHitTesting(false)
                .help(Language.shared.text("agent.working_here", fallback: "A coding agent is working in this tab"))
                .transition(.opacity)
        } else if tab.agent {
            Circle()
                .strokeBorder(Palette.muted, lineWidth: 1)
                .frame(width: 5.5, height: 5.5)
                .padding(1.5)
                .background(Circle().fill(Palette.ground))
                .offset(x: 3, y: 3)
                .allowsHitTesting(false)
                .help(Language.shared.text("Opened by a coding agent", fallback: "Opened by a coding agent"))
        }
    }
}

/// File › Stop Agent: there while one is connected, and stopping every
/// one when there are several; each card's or pill's Stop is for its own.
struct StopAgentMenuItem: View {
    @ObservedObject private var agents = AgentControl.shared

    var body: some View {
        let allowed = agents.allowed
        Button(allowed.count > 1 ? "Stop All Agents" : "Stop \(allowed.first?.client ?? "Agent")") {
            AgentControl.shared.stopSession()
        }
        .shortcut("file.stopAgent")
        .disabled(allowed.isEmpty)
    }
}

/// What the line says.
enum AgentWords {
    @MainActor
    static func line(_ session: AgentSession) -> String {
        session.busy
            ? Language.shared.format("agent.is_using", fallback: "%@ is using Search", session.displayName)
            : Language.shared.format("agent.idle", fallback: "%@, idle", session.displayName)
    }

    /// Said for a few seconds once let in without asking.
    @MainActor
    static func admitted(_ session: AgentSession) -> String {
        Language.shared.format("agent.let_in", fallback: "%@ let in automatically", session.displayName)
    }

    /// In the strip, where there is room for one short line.
    @MainActor
    static func short(_ session: AgentSession) -> String {
        session.auto
            ? Language.shared.format("agent.short_auto", fallback: "%@ · Allowed automatically", line(session))
            : line(session)
    }
}

/// "Claude Code wants to use Search", Allow or Don't Allow.
struct AgentQuestion: View {
    @ObservedObject var session: AgentSession
    @ObservedObject private var language = Language.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "cursorarrow.rays")
                    .font(.system(size: 13))
                    .foregroundStyle(Palette.muted)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 4) {
                    Text(language.format("agent.wants_access", fallback: "“%@” wants to use Search", session.client))
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Palette.ink)
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // Ticked only by a fresh click on it, as Allow is pressed.
            Toggle(isOn: Binding(
                get: { session.wantsTabs },
                set: { _ in AgentControl.shared.toggleTabs(event: NSApp.currentEvent) })) { Text("ui.let_it_see_my_open_tabs", bundle: Language.resources) }
                .toggleStyle(.checkbox)
                .background(ClickSpot { AgentControl.shared.tabsBox = $0 })
                .font(.system(size: 12))
                .foregroundStyle(Palette.ink)
                .padding(.leading, 23)
            // Offered only for a program its signature names (AgentTrust);
            // otherwise, why not.
            if let why = session.noAlways {
                Text(Language.shared.format("agent.cant_remember", fallback: "Can't be remembered: %1$@.", why))
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 23)
            } else {
                Toggle(isOn: Binding(
                    get: { session.wantsAlways },
                    set: { _ in AgentControl.shared.toggleAlways(event: NSApp.currentEvent) })) {
                    Text(Language.shared.format("agent.always_allow", fallback: "Always allow %@", session.client))
                }
                    .toggleStyle(.checkbox)
                    .background(ClickSpot { AgentControl.shared.alwaysBox = $0 })
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.ink)
                    .padding(.leading, 23)
                    .help(alwaysHelp)
            }
            HStack(spacing: 12) {
                Spacer(minLength: 8)
                // This one and every agent waiting its turn, and nobody new
                // for a few seconds: always there, for a client that asks
                // again each time it is told no.
                Button { AgentControl.shared.answer(session, allow: false, all: true, event: NSApp.currentEvent) } label: {
                    Text(Language.shared.text("Don't Allow All", fallback: "Don't Allow All"))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                        .background(ClickSpot { AgentControl.shared.refuseAllButton = $0 })
                }
                .help(Language.shared.text("Refuse this agent and every one waiting to ask, and take no new ones for a few seconds.", fallback: "Refuse this agent and every one waiting to ask, and take no new ones for a few seconds."))
                Button { AgentControl.shared.answer(session, allow: false, event: NSApp.currentEvent) } label: {
                    Text("ui.don_t_allow_6c13f8", bundle: Language.resources)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                        .background(ClickSpot { AgentControl.shared.refuseButton = $0 })
                }
                Button { AgentControl.shared.answer(session, allow: true, event: NSApp.currentEvent) } label: {
                    Text("ui.allow", bundle: Language.resources)
                        .foregroundStyle(Palette.ground)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Palette.ink, in: Capsule())
                        .background(ClickSpot { AgentControl.shared.allowButton = $0 })
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(Palette.ink)
            .buttonStyle(.plain)
        }
        .frame(maxWidth: 420, alignment: .leading)
        .padding(16)
        .background(Palette.ground, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 20, y: 6)
        .padding(.horizontal, 16)
    }

    private var alwaysHelp: String {
        guard let launcher = session.launcher else { return "" }
        return "Next time, if it is started by \(launcher.name), signed by \(launcher.who), and calls itself “\(session.client)”, "
            + "it is let in without asking, for 30 days at most and 7 after it was last used, seeing only its own tabs. "
            + "Stop shows as ever, and stopping it asks again next time. Forget it in Settings › About › Developer."
    }

    /// The name is the program's own word for itself; this is macOS's.
    private var detail: String { AgentQuestion.detail(program: session.program, askedFor: session.askedFor, language: language) }

    /// Where it will work, said either way: an agent that named no space or
    /// profile works in the window in front, and the question says so
    /// rather than saying nothing (#2147).
    static func detail(program: String, askedFor: String?, language: Language = .shared) -> String {
        if let place = askedFor {
            if program.isEmpty {
                return language.format("agent.details_place", fallback: "It asked to work in %1$@. It works in tabs of its own while you watch, until you press Stop. It never sees passwords, card numbers, private tabs or Settings.", place)
            }
            return language.format("agent.details_from_place", fallback: "From %1$@ on this Mac. It asked to work in %2$@. It works in tabs of its own while you watch, until you press Stop. It never sees passwords, card numbers, private tabs or Settings.", program, place)
        }
        if program.isEmpty {
            return language.text("agent.details", fallback: "It didn't say where to work, so it works in this window's space and profile. It works in tabs of its own while you watch, until you press Stop. It never sees passwords, card numbers, private tabs or Settings.")
        }
        return language.format("agent.details_from", fallback: "From %@ on this Mac. It didn't say where to work, so it works in this window's space and profile. It works in tabs of its own while you watch, until you press Stop. It never sees passwords, card numbers, private tabs or Settings.", program)
    }
}

/// An AppKit view the size of the control it sits behind, so a click can be
/// checked to have landed on that control (AgentRules.isClick). It takes no
/// clicks itself.
private struct ClickSpot: NSViewRepresentable {
    let made: (NSView) -> Void

    final class Spot: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> NSView {
        let view = Spot()
        made(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
