import XCTest

/// Walks the app the way a person would. Each test launches it afresh; screenshots go to /tmp/shots.
final class CheckTests: XCTestCase {
    let app = XCUIApplication()

    override func setUp() {
        continueAfterFailure = true
        app.launchArguments = ["-artworkLookup", "NO", "-lyricsLookup", "NO", "-musicBrainzLookup", "NO", "-transferLiveActivity", "NO",
                               "-selectedTab", "library", "-library.sort", "Title"]
        app.launch()
        XCTAssertTrue(app.buttons["Albums"].firstMatch.waitForExistence(timeout: 60)); page("Albums")
        XCTAssertTrue(has("A Album 000").waitForExistence(timeout: 90), "library didn't load")
    }
    override func tearDown() {
        XCTAssertNotEqual(app.state, .notRunning, "the app is gone")
        shot("end")
    }

    func shot(_ name: String) {
        let test = self.name.split(separator: " ").last.map { $0.dropLast() } ?? ""
        try? FileManager.default.createDirectory(atPath: "/tmp/shots", withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().image.jpegData(compressionQuality: 0.5)?.write(to: URL(fileURLWithPath: "/tmp/shots/\(test)-\(name).jpg"))
    }
    func note(_ text: String) { print("NOTE \(self.name) \(text)") }
    func has(_ text: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch }
    func text(_ text: String) -> XCUIElement { app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch }
    func symbol(_ names: String...) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier IN %@ OR label IN %@", names, names)).firstMatch
    }
    @discardableResult func tap(_ element: XCUIElement, _ what: String, timeout: Double = 8) -> Bool {
        guard element.waitForExistence(timeout: timeout) else {
            XCTFail("no \(what)")
            note("missing \(what); buttons: " + app.buttons.allElementsBoundByIndex.prefix(60).map { "\($0.identifier)|\($0.label)" }.joined(separator: " ; "))
            shot("missing-" + what.replacingOccurrences(of: " ", with: "_"))
            return false
        }
        if element.isHittable { element.tap() } else { element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        return true
    }
    func tab(_ name: String) { tap(app.tabBars.buttons[name].firstMatch, "tab \(name)") }
    func back() { app.navigationBars.buttons.element(boundBy: 0).tap(); sleep(1) }
    func page(_ name: String) {
        let hit = app.buttons.matching(NSPredicate(format: "label == %@", name)).allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(hit, "no \(name) button"); hit?.tap(); sleep(1)
    }
    func open(_ album: String) {
        for _ in 0..<12 {
            let card = has(album)
            if card.exists, card.frame.midY < app.frame.height * 0.72 { break }
            app.swipeUp(velocity: .slow)
        }
        tap(has(album), album); XCTAssertTrue(app.buttons["Play"].firstMatch.waitForExistence(timeout: 10)) }
    func play(_ album: String) { open(album); app.buttons["Play"].firstMatch.tap(); sleep(2) }
    func openPlayer(_ title: String) {
        let pill = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", title)).allElementsBoundByIndex.first
        XCTAssertNotNil(pill, "no mini player"); pill?.tap(); sleep(2)
        note("player: " + app.buttons.allElementsBoundByIndex.map { "\($0.identifier)|\($0.label)" }.joined(separator: " ; "))
    }

    func test02Player() {
        play("A Album 000")
        shot("album"); openPlayer("Song 000-1"); shot("player")
        note("player buttons: " + app.buttons.allElementsBoundByIndex.map { "\($0.identifier)|\($0.label)" }.joined(separator: " ; "))
        tap(symbol("forward.fill", "Forward", "Fast Forward"), "next"); sleep(2)
        XCTAssertTrue(text("Song 000-2").exists, "next didn't go to song 2")
        tap(symbol("list.bullet", "List", "Bulleted List"), "queue button"); sleep(1); shot("queue")
        XCTAssertTrue(text("Up Next").exists, "queue didn't open")
        tap(symbol("shuffle", "Shuffle"), "shuffle"); sleep(1); shot("queue-shuffled")
        tap(symbol("shuffle", "Shuffle"), "shuffle"); sleep(1)
        XCTAssertTrue(text("Song 000-3").exists, "order not back after shuffle off")
        tap(symbol("repeat", "Repeat"), "repeat"); sleep(1); shot("queue-repeat")
        tap(symbol("quote.bubble", "Quote Bubble"), "lyrics button"); sleep(2); shot("lyrics-none")
        tap(symbol("ellipsis", "More"), "more"); sleep(1); shot("more")
        app.swipeDown(velocity: .fast); sleep(1)
    }

    func test03SongEnds() {
        play("C Album 002"); openPlayer("Song 002-1")
        // Near the end of the scrub bar, then wait for the next song.
        let times = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '-'")).firstMatch
        XCTAssertTrue(times.waitForExistence(timeout: 5), "no remaining time")
        let bar = times.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).withOffset(CGVector(dx: -12, dy: -16))
        bar.tap(); sleep(1); shot("near-end"); note("remaining after seek: \(times.label)")
        XCTAssertTrue(text("Song 002-2").waitForExistence(timeout: 25), "didn't go on to the next song by itself")
        shot("next-song")
    }

    func test04Lyrics() {
        play("Aa Lyrics"); openPlayer("歌 utf-8")
        tap(symbol("quote.bubble", "Quote Bubble"), "lyrics button"); sleep(4); shot("utf8")
        XCTAssertTrue(text("心に穴が空いた").exists, "no lyrics (UTF-8 .lrc)")
        note("texts: " + app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | "))
        tap(symbol("forward.fill", "Forward", "Fast Forward"), "next"); sleep(4); shot("sjis")
        XCTAssertTrue(text("心に穴が空いた").exists, "Shift JIS .lrc isn't readable")
        note("texts sjis: " + app.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " | "))
    }

    func test05BrokenFile() {
        play("Aa Broken"); shot("album"); openPlayer("Good One")
        tap(symbol("forward.fill", "Forward", "Fast Forward"), "next"); sleep(5); shot("after-next")
        XCTAssertTrue(text("Good Three").exists, "the unplayable song wasn't skipped")
    }

    func test12DeadPlay() {
        play("Ab Dead"); sleep(4); shot("failed")
        let play = symbol("play.fill", "Play"); note("mini player: play \(play.exists), pause \(symbol("pause.fill").exists)")
        app.buttons.matching(identifier: "play.fill").firstMatch.tap(); sleep(3); shot("after-play")
        note("after tapping play: pause \(symbol("pause.fill").exists)")
    }

    func test06EditSong() {
        play("D Album 003")
        has("Song 003-2").press(forDuration: 1.2); sleep(1); shot("menu")
        for _ in 0..<3 where !app.buttons["Edit Info…"].isHittable { app.swipeUp() }
        tap(app.buttons["Edit Info…"].firstMatch, "Edit Info"); sleep(2)
        let field = app.textFields.element(boundBy: 0)
        field.tap(); field.typeText("ZZ"); shot("editor")
        tap(app.buttons["Save"].firstMatch, "Save"); sleep(5); shot("saved")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'ZZ'")).firstMatch.exists, "edited title isn't on the album page")
        back(); page("Songs"); let search = app.textFields["Search your library"]; search.tap(); search.typeText("ZZ"); sleep(2); shot("search")
        XCTAssertTrue(has("ZZ").exists, "edited title isn't in Songs")
    }

    func test07RenameKeepsFavorite() {
        open("E Album 004")
        tap(symbol("star", "Favorite"), "star"); sleep(1); shot("starred")
        tap(symbol("ellipsis.circle", "More"), "album menu"); sleep(1); shot("album-menu")
        for _ in 0..<3 where !app.buttons["Edit Album Info…"].isHittable { app.swipeUp() }
        tap(app.buttons["Edit Album Info…"].firstMatch, "Edit Album Info"); sleep(2)
        let field = app.textFields.element(boundBy: 0); field.tap(); field.typeText("QQ")
        tap(app.buttons["Save"].firstMatch, "Save"); sleep(8); shot("renamed")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'QQ'")).firstMatch.exists, "new album name isn't shown")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'star.fill'")).firstMatch.exists, "the album lost its favorite when it was renamed")
    }

    func test08Playlist() {
        page("Playlists"); shot("list")
        tap(has("New Playlist"), "New Playlist"); sleep(1)
        app.alerts.textFields.firstMatch.typeText("Lab List"); app.alerts.buttons["Create"].tap(); sleep(1)
        page("Albums"); open("F Album 005")
        has("Song 005-1").press(forDuration: 1.2); sleep(1)
        tap(app.buttons["Add to Playlist…"].firstMatch, "Add to Playlist"); sleep(1); shot("add")
        tap(has("Lab List"), "Lab List"); sleep(1); back()
        page("Playlists"); tap(has("Lab List"), "Lab List"); sleep(1); shot("detail")
        XCTAssertTrue(has("Song 005-1").exists || text("Song 005-1").exists, "the song isn't in the playlist")
    }

    func test09Delete() {
        play("G Album 006")
        has("Song 006-2").press(forDuration: 1.2); sleep(1)
        for _ in 0..<3 where !app.buttons["Delete from Library"].isHittable { app.swipeUp() }
        tap(app.buttons["Delete from Library"].firstMatch, "Delete from Library"); sleep(1); shot("confirm")
        tap(app.buttons["Delete"].firstMatch, "Delete"); sleep(4); shot("deleted")
        XCTAssertFalse(has("Song 006-2").exists, "deleted song still shown")
        XCTAssertTrue(text("Song 006-1").exists, "the playing song went away too")
    }

    func test10SelectThenSwipe() {
        app.buttons["Select"].firstMatch.tap(); has("A Album 000").tap(); sleep(1); shot("selecting")
        page("Artists"); shot("artists")
        XCTAssertFalse(app.buttons["Delete"].firstMatch.exists && !app.buttons["Done"].firstMatch.exists,
                       "the selection bar stays on Artists with no Done button")
    }

    func test11Background() {
        play("H Album 007"); XCUIDevice.shared.press(.home); sleep(6); app.activate(); sleep(3); shot("back")
        XCTAssertTrue(symbol("pause.fill", "Pause").exists, "playback stopped in the background")
        for name in ["Downloads", "Search"] { tab(name); sleep(1); shot(name) }
    }
}
