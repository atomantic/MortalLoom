import XCTest

/// Deep links that land from a different page (or a terminated app) must still
/// open their sheet — the destination view isn't mounted when the link arrives.
@MainActor
final class DeepLinkSheetTests: XCTestCase {
    /// `SampleData.apexId`.
    private static let reflectLink = "mortalloom://goal/A0000000-0000-0000-0000-000000000001/reflect"
    private static let weeklyLink = "mortalloom://review/weekly"

    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-sample-data", "-hasCompletedOnboarding", "1", "-force-pro"]
    }

    func testReflectLinkOpensSheetFromOverview() throws {
        app.launch()
        XCTAssertTrue(app.buttons["bottom-tab-more"].waitForExistence(timeout: 30))
        try openInRunningApp(Self.reflectLink)
        XCTAssertTrue(app.navigationBars["Reflect"].waitForExistence(timeout: 30))
    }

    func testWeeklyReviewLinkOpensSheetFromGoals() throws {
        app.launch()
        let goals = app.buttons["Goals"].firstMatch
        XCTAssertTrue(goals.waitForExistence(timeout: 30))
        goals.tap()
        XCTAssertTrue(app.staticTexts["Life Goals"].waitForExistence(timeout: 5))
        try openInRunningApp(Self.weeklyLink)
        XCTAssertTrue(app.navigationBars["Weekly Review"].waitForExistence(timeout: 30))
    }

    func testReflectLinkOpensSheetFromColdLaunch() throws {
        // `XCUIApplication.open` relaunches the app with `launchArguments`.
        app.open(try XCTUnwrap(URL(string: Self.reflectLink)))
        XCTAssertTrue(app.navigationBars["Reflect"].waitForExistence(timeout: 30))
    }

    /// Delivers the link without relaunching, as a widget tap does, confirming
    /// the system's "Open in MortalLoom?" prompt if it appears.
    private func openInRunningApp(_ link: String) throws {
        XCUIDevice.shared.system.open(try XCTUnwrap(URL(string: link)))
        let confirm = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Open"]
        if confirm.waitForExistence(timeout: 5) { confirm.tap() }
    }
}
