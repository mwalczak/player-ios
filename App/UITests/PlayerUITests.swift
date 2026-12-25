import XCTest

/// The app on a simulator against tools/mock_server.py: a provider that allows one stream at a
/// time, with channels like Polish TV (MP2 and AC3 sound), one that's off and one that's silent.
final class PlayerUITests: XCTestCase {
    private var app: XCUIApplication!
    private var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    override func setUp() {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["BUNNY_TEST_SERVER"] = "http://127.0.0.1:8099"
        app.launch()
    }

    func testSignInWatchAndZap() throws {
        shot("1 login")
        signIn()

        // The setup saved by "another device" is there.
        XCTAssertTrue(app.staticTexts["Evening"].waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Poland"].waitForExistence(timeout: 10))
        shot("2 home")

        tab("Live TV")
        XCTAssertTrue(app.staticTexts["United Kingdom"].waitForExistence(timeout: 5))
        shot("3 live tv")
        app.staticTexts["Poland"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["PL: TVP 1 HD"].waitForExistence(timeout: 5))
        shot("4 category")
        app.staticTexts["PL: TVP 1 HD"].tap()
        wait("playing PL: TVP 1 HD", 30)
        sleep(2)
        shot("5 playing")

        // Both sound tracks (MP2 and AC3) are offered.
        let picture = app.otherElements["picture"]
        controls()
        XCTAssertTrue(app.buttons["Sound: 2 tracks"].exists)

        app.buttons["Next channel"].tap()
        wait("playing PL: TVN HD", 30)
        sleep(1)
        shot("6 next")

        // Polsat is off: its other feed comes on instead.
        controls()
        app.buttons["Next channel"].tap()
        wait("playing PL: Polsat FHD (Backup)", 40)
        shot("7 failover")

        // Kino Fabuła is silent: it's skipped.
        controls()
        app.buttons["Next channel"].tap()
        wait("playing PL: TVP Info", 60)
        shot("8 after a silent channel")

        controls()
        app.buttons["Channel list"].tap()
        XCTAssertTrue(app.navigationBars["Poland"].waitForExistence(timeout: 5))
        shot("9 channel list")
        app.buttons["Done"].tap()

        // Away and back: the stream is let go of, then the live picture returns.
        XCUIDevice.shared.press(.home)
        sleep(2)
        app.activate()
        wait("playing PL: TVP Info", 30)
        XCTAssertTrue(picture.exists)

        controls()
        app.buttons["Close"].tap()
        XCTAssertTrue(app.navigationBars["Poland"].waitForExistence(timeout: 5))
    }

    func testSearchAndSettings() {
        signIn()
        XCTAssertTrue(app.staticTexts["Evening"].waitForExistence(timeout: 15))
        tab("Search")
        XCTAssertTrue(app.buttons["tnt sport"].waitForExistence(timeout: 5))
        let field = app.searchFields.firstMatch
        field.tap()
        field.typeText("sport tnt")
        XCTAssertTrue(app.staticTexts["UK: TNT Sports 2 FHD"].waitForExistence(timeout: 5))
        shot("search")
        // The keyboard covers the tabs.
        app.buttons["Cancel"].firstMatch.tap()
        tab("Settings")
        // The row reads as one: "Share code, ABCD-EFGH".
        let code = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'ABCD-EFGH' OR value CONTAINS 'ABCD-EFGH'")).firstMatch
        let found = code.waitForExistence(timeout: 15)
        shot("settings")
        XCTAssertTrue(found)
    }

    func testAWrongPasswordIsReported() {
        signIn(password: "wrong")
        let error = app.staticTexts["login-error"].waitForExistence(timeout: 20)
        shot("wrong password")
        XCTAssertTrue(error)
    }

    private func signIn(password: String = "demo") {
        type(app.textFields["Server URL"], "127.0.0.1:8099")
        type(app.textFields["Username"], "demo")
        type(app.secureTextFields["Password"], password + "\n")
    }

    /// At the bottom on an iPhone, at the top on an iPad.
    private func tab(_ name: String) {
        let bottom = app.tabBars.buttons[name]
        (bottom.exists ? bottom : app.buttons[name].firstMatch).tap()
    }

    private func type(_ field: XCUIElement, _ text: String) {
        XCTAssertTrue(field.waitForExistence(timeout: 20))
        field.tap()
        field.typeText(text)
    }

    /// Shows the player's controls when they've hidden themselves.
    private func controls() {
        if app.buttons["Close"].exists { return }
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.buttons["Close"].waitForExistence(timeout: 5))
    }

    private func wait(_ state: String, _ seconds: Double) {
        let picture = app.otherElements["picture"]
        let done = expectation(for: NSPredicate(format: "value == %@", state), evaluatedWith: picture)
        if XCTWaiter().wait(for: [done], timeout: seconds) != .completed {
            shot("stuck")
            XCTFail("expected “\(state)”, got “\(picture.exists ? picture.value as? String ?? "" : "no picture")”")
        }
    }

    private func shot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = (isPad ? "ipad " : "iphone ") + name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
