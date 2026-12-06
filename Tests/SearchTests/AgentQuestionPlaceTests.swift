import XCTest
@testable import Search

/// The question says where an agent will work, named or not (#2147).
@MainActor
final class AgentQuestionPlaceTests: XCTestCase {
    func testNamedPlace() {
        let language = Language.shared
        let previous = language.selection
        language.select(.english)
        defer { language.select(previous) }
        let text = AgentQuestion.detail(program: "Terminal", askedFor: "Work")
        XCTAssertTrue(text.contains("It asked to work in Work."))
        XCTAssertFalse(text.contains("didn't say"))
    }

    func testNoPlaceIsSaidPlainly() {
        let language = Language.shared
        let previous = language.selection
        language.select(.english)
        defer { language.select(previous) }
        let text = AgentQuestion.detail(program: "", askedFor: nil)
        XCTAssertTrue(text.hasPrefix("It didn't say where to work, so it works in this window's space and profile."))
    }
}
