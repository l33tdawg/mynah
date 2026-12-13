import XCTest
@testable import MynahMac

final class SettingsSearchTests: XCTestCase {
    func testUnfilteredPageStartsWithModelsAndCalls() {
        let groups = SettingsGroupTitle.results(for: "  ")
        XCTAssertEqual(groups, SettingsGroupTitle.allCases)
        XCTAssertEqual(Array(groups.prefix(2)), [.brain, .calls])
    }

    func testFindCallSetupByModelOrTask() {
        for query in ["Persona", "GEMMA", "call model", "download voice", "voice   calls"] {
            XCTAssertEqual(SettingsGroupTitle.results(for: query).first, .brain, query)
        }
        XCTAssertEqual(SettingsGroupTitle.results(for: "voice speed"), [.calls])
        XCTAssertEqual(SettingsGroupTitle.results(for: "link WhatsApp"), [.phone])
        XCTAssertEqual(SettingsGroupTitle.results(for: "calendar sync"), [.calendar])
        XCTAssertTrue(SettingsGroupTitle.results(for: "unrelated").isEmpty)
    }
}
