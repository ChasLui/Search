import SwiftUI

private struct TabShortcutNumbers: EnvironmentKey {
    static let defaultValue: [UUID: Int] = [:]
}

extension EnvironmentValues {
    var tabShortcutNumbers: [UUID: Int] {
        get { self[TabShortcutNumbers.self] }
        set { self[TabShortcutNumbers.self] = newValue }
    }
}

struct TabShortcutNumber: View {
    @ObservedObject private var language = Language.shared
    let number: Int
    /// A space's number (idea 1451), on the other key from the tabs'.
    var space = false

    var body: some View {
        Text(String(number))
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(Palette.ink.opacity(0.65))
            .frame(width: 15, height: 15)
            .allowsHitTesting(false)
            .accessibilityLabel(Text(KeyCombo.spacesOnCommand != space
                ? Language.shared.format("accessibility.control_number", fallback: "Control %1$ld", number)
                : Language.shared.format("accessibility.command_number", fallback: "Command %1$ld", number)))
    }
}
