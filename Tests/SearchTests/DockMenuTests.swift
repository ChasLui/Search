import AppKit
import XCTest
@testable import Search

/// The Dock icon's menu: New Window and New Private Tab (idea 1490).
@MainActor
final class DockMenuTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    func testDockMenuOffersNewWindowAndPrivateTab() throws {
        let language = Language.shared
        let previousLanguage = language.selection
        language.select(.english)
        defer { language.select(previousLanguage) }
        let links = Links()
        let menu = try XCTUnwrap(links.applicationDockMenu(NSApplication.shared))
        XCTAssertEqual(menu.items.map(\.title), ["New Window", "New Private Tab"])
        XCTAssertTrue(menu.items.allSatisfy { $0.target === links && $0.action != nil })
    }
}
