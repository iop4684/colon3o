import XCTest

final class NavTests: XCTestCase {
    let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = false
        app.launchArguments = ["-artworkLookup", "NO", "-lyricsLookup", "NO", "-musicBrainzLookup", "NO", "-transferLiveActivity", "NO"]
        app.launch()
        XCTAssertTrue(tile("A Album 000").waitForExistence(timeout: 60), "library didn't load")
    }

    func tile(_ name: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
    }
    func tab(_ name: String) { app.tabBars.buttons[name].firstMatch.tap() }
    func page(_ name: String) {
        let hit = app.buttons.matching(identifier: name).allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(hit, "no \(name) button"); hit?.tap()
    }

    func startPlaying() {
        tile("A Album 000").tap()
        XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 10))
        app.buttons["Play"].firstMatch.tap()
        sleep(2)
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    func test1Works() {
        startPlaying()
        page("Songs"); XCTAssertTrue(tile("A Song").waitForExistence(timeout: 10)); sleep(1)
        page("Artists"); XCTAssertTrue(tile("Artist").waitForExistence(timeout: 10)); sleep(1)
        page("Playlists"); XCTAssertTrue(tile("Favorite Songs").waitForExistence(timeout: 10)); sleep(1)
        page("Albums"); sleep(1)
        for name in ["Downloads", "Search", "Settings", "Library"] { tab(name); sleep(1) }
        let field = app.textFields["Search your library"]
        field.tap(); field.typeText("Album 017")
        XCTAssertTrue(tile("R Album 017").waitForExistence(timeout: 10)); sleep(1)
        app.buttons["Cancel"].firstMatch.tap()
        XCTAssertTrue(tile("A Album 000").waitForExistence(timeout: 10))
        // Selecting
        app.buttons["Select"].firstMatch.tap(); tile("A Album 000").tap(); sleep(1); app.buttons["Done"].firstMatch.tap()
        // The full player
        app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Song 000-'")).firstMatch.tap()
        sleep(3)
    }

    func measureCPU(_ body: () -> Void) {
        let options = XCTMeasureOptions(); options.iterationCount = 4
        measure(metrics: [XCTCPUMetric(application: app)], options: options, block: body)
    }

    func test2Tabs() {
        startPlaying()
        measureCPU { for _ in 0..<4 { for name in ["Downloads", "Search", "Settings", "Library"] { tab(name) } } }
    }
    func test3Pages() {
        startPlaying()
        measureCPU { for _ in 0..<2 { for name in ["Songs", "Artists", "Playlists", "Albums"] { page(name) } } }
    }
    func test4Albums() {
        startPlaying()
        measureCPU { for _ in 0..<4 { tile("A Album 000").tap(); app.navigationBars.buttons.element(boundBy: 0).tap() } }
    }
    func test5Scroll() {
        startPlaying()
        measureCPU { for _ in 0..<4 { app.swipeUp(velocity: .fast) }; for _ in 0..<4 { app.swipeDown(velocity: .fast) } }
    }
    func test6Idle() {
        startPlaying()
        measureCPU { sleep(22) }
    }
    func test7Reopen() {
        startPlaying()
        measureCPU { XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(3) }
    }
}
