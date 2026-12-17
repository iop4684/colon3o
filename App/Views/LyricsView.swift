import SwiftUI

/// Apple Music-style lyrics: the current line bright, the rest dimmed and softly blurred,
/// auto-scrolling with playback. Tap a line to jump there.
struct LyricsView: View {
    let track: Track
    let albumTitle: String?
    let position: Double
    let onSeek: (Double) -> Void

    @EnvironmentObject private var router: AppRouter
    @ObservedObject private var preferences = LyricsPreferences.shared
    @State private var lyrics: Lyrics?
    @State private var isLoading = true
    /// How each online source's lookup stands, for the loading screen.
    @State private var progress: [LyricsSource: LyricsSourceStatus] = [:]
    /// Where the romaji written by people stands, for the line under the lyrics.
    @State private var romajiNote: String?
    /// Where the lyrics on screen were fetched from (nil for files you added).
    @State private var fetchedFrom: String?
    /// Where each line sits in the lyrics column (before scrolling), to bring the current one into place.
    /// The lyrics' scroll position, moved to the current line and by your finger.
    @State private var scroll = ScrollPosition(idType: Int.self)
    /// Set while you're scrolling the lyrics yourself (until they return to the current line).
    @State private var userScrolling = false
    /// Where a hand scroll started, to tell a real scroll from a light touch.
    @State private var scrollStart: CGFloat = 0
    /// The current line, kept for the return to it after you've scrolled away.
    @State private var currentLine = -1
    @State private var browsing = false
    @State private var browseEnd: Task<Void, Never>?
    /// Romaji for Japanese lines, by line id (synced) or line number (plain).
    @State private var romaji: [Int: [Romaji.Piece]] = [:]
    /// Bumped when the romaji changes, so the column can compare one number instead of all of it.
    @State private var romajiVersion = 0
    /// UtaTime's English translation, by line id (synced) or line number (plain).
    @State private var translations: [Int: String] = [:]
    /// The lyrics as fetched, before lines sharing one translated line are merged.
    @State private var fetched: Lyrics?
    /// Romaji and translation written by people, once looked up.
    @State private var human: HumanRomaji?
    /// The load under way. A load that was replaced (Search Lyrics Again, lyrics picked by hand,
    /// another song) carries on in the background until its next step, so every step checks it's
    /// still the current one before touching what's shown.
    @State private var loadToken = UUID()
    /// The song's lines when it's Japanese, worked out once per load rather than on every redraw
    /// (this view redraws several times a second as the song plays).
    @State private var japaneseLines: [String] = []
    @AppStorage(LyricsView.translationKey) private var showTranslation = true
    @AppStorage(LyricsView.romajiKey) private var showRomaji = true
    @AppStorage(PerformanceTest.noFadeKey) private var noFade = false
    @AppStorage(PerformanceTest.noSweepKey) private var noSweep = false

    static let romajiKey = "lyrics.showRomaji"
    static let translationKey = "lyrics.showTranslation"

    var body: some View {
        Group {
            if isLoading {
                loadingSteps
            } else {
                switch lyrics {
                case let .synced(lines):
                    synced(lines)
                case let .plain(lines):
                    plain(lines)
                case .instrumental:
                    message("Instrumental", systemImage: "music.note")
                case .notFound:
                    // Laid out in one stack (no overlay/offset), so the "Checked …" line always sits
                    // between the title and the buttons, wrapping instead of running under them.
                    VStack(spacing: 0) {
                        VStack(spacing: 10) {
                            Image(systemName: "quote.bubble").font(.largeTitle)
                            Text("No lyrics found").font(.headline)
                        }
                        .foregroundStyle(.white.opacity(0.6))
                        Text("Checked " + (preferences.source(for: track.id).map { [$0] } ?? LyricsSource.allCases).spoken)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.45))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 8)
                            .padding(.horizontal, 32)
                        VStack(spacing: 12) {
                            Button("Find Lyrics\u{2026}") { router.findLyrics(for: track) }
                                .buttonStyle(.borderedProminent)
                            Button("Import .lrc File\u{2026}") { router.importLyrics(for: track) }
                                .buttonStyle(.bordered)
                        }
                        .padding(.top, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case nil:
                    VStack(spacing: 12) {
                        message("Couldn't load lyrics", systemImage: "wifi.exclamationmark")
                        Button("Try Again") { Task { await load() } }
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        // Where the lyrics came from, shown by the player under the time and quality row rather
        // than over the bottom lines here.
        .preference(key: LyricsCreditKey.self, value: credit)
        .task(id: "\(track.id)#\(router.lyricsRevision)") { await load() }
        .onChange(of: showTranslation) { _, _ in Task { await showHuman() } }
    }

    /// "Lyrics: …" (with any timing shift) and where the romaji and translation came from, and for
    /// Japanese songs the lines to match a translation picked on LyricsTranslate against.
    private var credit: LyricsCredit? {
        guard !isLoading, fetchedFrom != nil || romajiNote != nil else { return nil }
        let shift = preferences.offset(for: track.id)
        let from = fetchedFrom.map { "Lyrics: \($0)" + (shift == 0 ? "" : String(format: " (%+.1f s)", shift)) }
        return LyricsCredit(text: [from, romajiNote].compactMap { $0 }.joined(separator: " · "), load: loadToken,
                            japaneseLines: japaneseLines, translationSource: human?.translationSource)
    }

    /// The sources in the order their lyrics are preferred, each with how its lookup stands.
    private var loadingSteps: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Looking for lyrics").font(.headline).foregroundStyle(.white.opacity(0.8))
            ForEach(LyricsSource.allCases.filter { progress[$0] != nil }, id: \.self) { source in
                HStack(spacing: 10) {
                    Group {
                        switch progress[source] {
                        case .found: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        case .nothing: Image(systemName: "minus.circle").foregroundStyle(.white.opacity(0.4))
                        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        default: ProgressView().tint(.white).controlSize(.small)
                        }
                    }
                    .frame(width: 22)
                    Text(source.rawValue).foregroundStyle(.white.opacity(0.85))
                    Spacer(minLength: 12)
                    Text(statusText(progress[source])).font(.caption).foregroundStyle(.white.opacity(0.5))
                }
            }
        }
        .font(.subheadline)
        .frame(width: 250)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeOut(duration: 0.2), value: progress)
    }

    private func statusText(_ status: LyricsSourceStatus?) -> String {
        switch status {
        case .found: "Found"
        case .nothing: "Not there"
        case .failed: "Couldn't reach"
        default: "Checking\u{2026}"
        }
    }

    private func load() async {
        let token = UUID()
        loadToken = token
        func current() -> Bool { loadToken == token && !Task.isCancelled }
        isLoading = true
        progress = [:]
        romajiNote = nil
        translations = [:]
        human = nil
        japaneseLines = []
        let file = LibraryStore.lyricsURL(for: track)
        var found = await Task.detached(priority: .userInitiated, operation: { LyricsService.localLyrics(at: file) }).value
        guard current() else { return }
        if found == nil {
            found = await LyricsService.shared.lyrics(title: track.title, artist: track.artist, album: albumTitle,
                                                      duration: track.duration, cacheKey: track.id, saveTo: file,
                                                      only: preferences.source(for: track.id),
                                                      onProgress: { if current() { progress = $0 } })
            guard current() else { return }
        }
        lyrics = found
        let source = await Task.detached { LyricsService.fetchedSource(of: file) }.value
        guard current() else { return }
        fetchedFrom = source
        fetched = lyrics
        let loaded = lyrics
        let automatic = await Task.detached(priority: .userInitiated) { Self.romanize(loaded, human: [:]) }.value
        guard current() else { return }
        romaji = automatic
        romajiVersion += 1
        // The lyrics show now, with the automatic romaji; romaji written by people replaces it when it arrives.
        isLoading = false
        // Romaji written by people (Musixmatch's, or UtaTime's), when the song has it, replaces the automatic
        // romaji line by line; it's fetched after the lyrics are on screen.
        if Self.isJapanese(loaded) {
            let lineTexts: [String]
            switch loaded {
            case let .synced(lines): lineTexts = lines.map(\.text)
            case let .plain(lines): lineTexts = lines
            default: lineTexts = []
            }
            japaneseLines = lineTexts
            romajiNote = "Romaji: checking\u{2026}"
            let human = await LyricsService.shared.romanized(cacheKey: track.id, title: track.title, artist: track.artist,
                                                             album: albumTitle, duration: track.duration, lines: lineTexts,
                                                             translationFrom: preferences.translationSource(for: track.id),
                                                             romajiFrom: preferences.romajiSource(for: track.id))
            guard current() else { return }
            romajiNote = Self.note(for: human)
            self.human = human
            await showHuman()
        }
        router.lyricsLoaded()
    }

    /// Puts the romaji and translation written by people on screen. With a translation shown,
    /// lines that split one of UtaTime's lines are merged back into one, so each block has its
    /// Japanese, romaji for all of it, then its translation.
    private func showHuman() async {
        guard let fetched, let human else { return }
        let token = loadToken
        let merge = showTranslation && !human.translation.isEmpty
        let shown = merge ? Self.merged(fetched, human: human) : (fetched, Self.translations(fetched, from: human.translation), [:])
        lyrics = shown.0
        translations = showTranslation ? shown.1 : [:]
        // A merged block's romaji is its lines' own, ahead of another source's romaji for the
        // block as one line (Musixmatch's, when its line is the whole block), so UtaTime's wins.
        let lines = human.lines.merging(shown.2) { _, merged in merged }
        let result = shown.0
        let written = await Task.detached(priority: .userInitiated) { Self.romanize(result, human: lines) }.value
        guard loadToken == token else { return }
        romaji = written
        romajiVersion += 1
    }

    /// The lyrics with each run of lines that split one of UtaTime's lines merged into one line
    /// (its words and timing kept), the translation by merged line, and romaji for the merged lines.
    private static func merged(_ lyrics: Lyrics, human: HumanRomaji) -> (Lyrics, [Int: String], [String: String]) {
        let texts: [String]
        switch lyrics {
        case let .synced(lines): texts = lines.map(\.text)
        case let .plain(lines): texts = lines
        default: return (lyrics, [:], [:])
        }
        // Runs of line numbers: a line joins the next when it goes on into it.
        var groups: [[Int]] = []
        var run: [Int] = []
        func isSung(_ text: String) -> Bool {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && trimmed != "♪"
        }
        for index in texts.indices {
            run.append(index)
            // Never into a pause (a blank line or ♪) or past the end.
            let carriesOn = human.continues.contains(UtaTime.lineID(index, texts[index]))
                && index + 1 < texts.count && isSung(texts[index + 1])
            if !carriesOn {
                groups.append(run)
                run = []
            }
        }
        var translations: [Int: String] = [:]
        var romaji: [String: String] = [:]
        var mergedTexts: [String] = []
        for (newIndex, group) in groups.enumerated() {
            let text = group.map { texts[$0] }.joined(separator: " ")
            mergedTexts.append(text)
            // Every translated line the block reaches, in order (usually just its last line's).
            let translated = group.compactMap { human.translation[UtaTime.lineID($0, texts[$0])] }
            if !translated.isEmpty { translations[newIndex] = translated.joined(separator: " ") }
            if group.count > 1 {
                // Each line's own romaji (UtaTime's, which matched them one by one), joined. A line
                // without any is read by this app, unless another source has the whole block as one.
                let parts = group.map { human.lines[Musixmatch.key(texts[$0])] }
                let found = parts.compactMap { $0 }.count
                if found == group.count || (found > 0 && human.lines[Musixmatch.key(text)] == nil) {
                    romaji[Musixmatch.key(text)] = zip(group, parts)
                        .compactMap { index, written in written ?? Romaji.of(texts[index]) }
                        .joined(separator: " ")
                }
            }
        }
        switch lyrics {
        case let .synced(lines):
            let result = groups.enumerated().map { newIndex, group -> LyricLine in
                let parts = group.map { lines[$0] }
                var words: [LyricWord] = []
                // Word-timed when any of its lines are: a line without word timings is swept as one
                // word over its own time, so each part lights up when it's sung, not all at once.
                if parts.contains(where: { !$0.words.isEmpty }) {
                    for (index, part) in parts.enumerated() {
                        var partWords = part.words
                        if partWords.isEmpty {
                            let end = index + 1 < parts.count ? parts[index + 1].time : part.wordsEnd
                            partWords = [LyricWord(time: part.time, text: part.text, end: end)]
                        }
                        // A space between the merged lines.
                        if index < parts.count - 1, var last = partWords.last, !last.text.hasSuffix(" ") {
                            last.text += " "
                            partWords[partWords.count - 1] = last
                        }
                        words += partWords
                    }
                }
                return LyricLine(id: newIndex, time: parts[0].time, text: mergedTexts[newIndex],
                                 words: words, wordsEnd: words.isEmpty ? nil : parts.last?.wordsEnd)
            }
            return (.synced(result), translations, romaji)
        default:
            return (.plain(mergedTexts), translations, romaji)
        }
    }

    nonisolated private static func isJapanese(_ lyrics: Lyrics?) -> Bool {
        switch lyrics {
        case let .synced(lines): return lines.contains { Romaji.containsJapanese($0.text) }
        case let .plain(lines): return lines.contains { Romaji.containsJapanese($0) }
        default: return false
        }
    }

    /// Each line's romaji: Musixmatch's (written by people) when it has that line, otherwise made here.
    /// The translation by line id (synced) or number (plain).
    private static func translations(_ lyrics: Lyrics?, from byKey: [String: String]) -> [Int: String] {
        guard !byKey.isEmpty else { return [:] }
        var result: [Int: String] = [:]
        switch lyrics {
        case let .synced(lines):
            for line in lines { if let text = byKey[UtaTime.lineID(line.id, line.text)] { result[line.id] = text } }
        case let .plain(lines):
            for (index, line) in lines.enumerated() { if let text = byKey[UtaTime.lineID(index, line)] { result[index] = text } }
        default: break
        }
        return result
    }

    /// Which sources were used in the end for the romaji and the translation.
    private static func note(for human: HumanRomaji) -> String {
        let romaji: String
        if human.romajiFromLyricsTranslate {
            romaji = "LyricsTranslate"
        } else {
            switch (human.fromMusixmatch, human.romajiFromUtaTime) {
            case (true, true): romaji = "UtaTime + Musixmatch"
            case (true, false): romaji = "Musixmatch"
            case (false, true): romaji = "UtaTime"
            case (false, false): romaji = "App Reading"
            }
        }
        return "Romaji: \(romaji)" + (human.translationSource.map { " · Translation: \($0)" } ?? "")
    }

    nonisolated private static func romanize(_ lyrics: Lyrics?, human: [String: String]) -> [Int: [Romaji.Piece]] {
        var result: [Int: [Romaji.Piece]] = [:]
        func pieces(_ text: String) -> [Romaji.Piece]? {
            guard Romaji.containsJapanese(text) else { return nil }
            if let written = human[Musixmatch.key(text)], let aligned = Romaji.pieces(written: written, for: text) {
                return capitalized(aligned)
            }
            return Romaji.pieces(text).map(capitalized)
        }
        // Every line starts with a capital, whichever source its romaji came from (a line that's
        // the second half of one of UtaTime's lines, or this app's own reading, starts lowercase).
        func capitalized(_ pieces: [Romaji.Piece]) -> [Romaji.Piece] {
            guard var first = pieces.first, let letter = first.text.first, letter.isLowercase else { return pieces }
            first.text = letter.uppercased() + first.text.dropFirst()
            return [first] + pieces.dropFirst()
        }
        switch lyrics {
        case let .synced(lines):
            for line in lines { result[line.id] = pieces(line.text) }
        case let .plain(lines):
            for (index, line) in lines.enumerated() { result[index] = pieces(line) }
        default:
            break
        }
        return result
    }

    /// PetitLyrics' timings run late: measured against Apple Music on the same song, its words
    /// land about three quarters of a second after the singing. Other sources are used as they are.
    /// Plus the song's own shift from Adjust Timing.
    private var timingLead: Double {
        (fetchedFrom == LyricsSource.petit.rawValue ? 0.75 : 0) + preferences.offset(for: track.id)
    }

    private func activeLine(in lines: [LyricLine]) -> Int {
        // Lead slightly so the highlight lands as the line starts.
        let now = position + 0.25 + timingLead
        var active = -1
        for line in lines {
            if line.time <= now { active = line.id } else { break }
        }
        return active
    }

    /// The lyrics column moves to keep the current line about a third of the way down. Like Apple
    /// Music, each line glides there on its own soft spring, the ones further down setting off a
    /// little later, so the column flows rather than jumping as one block.
    /// The lyrics scroll in an ordinary iOS scroll view: your finger, momentum and the scroll
    /// indicator are handled by iOS itself (as in Apple Music), and moving to the current line is
    /// a smooth glide of that same scroll view. The current line sits a third of the way down;
    /// the margins let the first and last lines get there too, and scrolling stops at them.
    private func synced(_ lines: [LyricLine]) -> some View {
        let active = activeLine(in: lines)
        return GeometryReader { geometry in
            ScrollView(.vertical) {
                LyricColumn(lines: lines,
                            romaji: showRomaji ? romaji : [:],
                            romajiVersion: showRomaji ? romajiVersion : -1,
                            translations: showTranslation ? translations : [:],
                            translationsOn: showTranslation,
                            active: active,
                            browsing: browsing,
                            position: noSweep ? 0 : position + timingLead,
                            sweeps: !noSweep,
                            onSeek: { [id = track.id] time in
                                // A tapped line plays from where it's shown, timing shift included.
                                onSeek(max(time - LyricsPreferences.shared.offset(for: id), 0))
                            })
                    .equatable()
                    .padding(.horizontal, 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition($scroll)
            .contentMargins(.top, geometry.size.height * Self.anchor, for: .scrollContent)
            .contentMargins(.bottom, geometry.size.height * (1 - Self.anchor), for: .scrollContent)
            .background(ScrollBounceDisabler())
            .onScrollPhaseChange { _, phase, context in
                switch phase {
                case .tracking, .interacting:
                    if !userScrolling {
                        userScrolling = true
                        scrollStart = context.geometry.contentOffset.y
                    }
                    browseEnd?.cancel()
                case .idle:
                    guard userScrolling else { return }
                    browseEnd?.cancel()
                    browseEnd = Task {
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        userScrolling = false
                        withAnimation(.easeInOut(duration: 0.4)) { browsing = false }
                        withAnimation(Self.glide) {
                            if currentLine < 0 { scroll.scrollTo(edge: .top) } else { scroll.scrollTo(id: currentLine, anchor: Self.anchorPoint) }
                        }
                    }
                default:
                    break
                }
            }
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, offset in
                // Lines only brighten for reading once you've really scrolled, so a light touch
                // never makes every line redraw.
                if userScrolling, !browsing, abs(offset - scrollStart) > Self.browseDistance {
                    withAnimation(.easeOut(duration: 0.25)) { browsing = true }
                }
            }
            .onChange(of: active, initial: true) { oldValue, newValue in
                currentLine = newValue
                // While you're reading elsewhere, stay where you are.
                guard !userScrolling else { return }
                if newValue < 0 {
                    // Back before the first line (a replay, repeat one, or a seek to the start):
                    // return to the top instead of staying wherever the song had got to.
                    if oldValue == newValue {
                        scroll.scrollTo(edge: .top)
                    } else {
                        withAnimation(Self.glide) { scroll.scrollTo(edge: .top) }
                    }
                } else if oldValue == newValue {
                    scroll.scrollTo(id: newValue, anchor: Self.anchorPoint)
                } else {
                    withAnimation(Self.glide) { scroll.scrollTo(id: newValue, anchor: Self.anchorPoint) }
                }
            }
            // New lyrics or lines merged for a translation (bumped with the romaji each time):
            // the current line can keep its number but sit somewhere else, so move to it again.
            .onChange(of: romajiVersion) { _, _ in
                guard !userScrolling, active >= 0 else { return }
                scroll.scrollTo(id: active, anchor: Self.anchorPoint)
            }
        }
        .mask(noFade ? AnyView(Color.black) : AnyView(fade))
    }

    /// The current line's place: a third of the way down.
    static let anchor: CGFloat = 0.3
    static let anchorPoint = UnitPoint(x: 0, y: anchor)
    /// How the lyrics move to a line: an even ease, no bounce.
    static let glide = Animation.smooth(duration: 0.6)
    /// How far you scroll before the lines brighten for reading.
    static let browseDistance: CGFloat = 40

    private func plain(_ lines: [String]) -> some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.isEmpty ? " " : line)
                            .font(.system(size: 26, weight: .bold))
                        if showRomaji, let pieces = romaji[index] {
                            Text(pieces.map(\.text).joined(separator: " ")).font(.system(size: 15, weight: .semibold)).opacity(0.75)
                        }
                        if showTranslation, let translation = translations[index] {
                            Text(translation).font(LyricsFont.translation).opacity(0.6).padding(.top, 2)
                        }
                    }
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .lyricCopyPopover(text: line, romaji: showRomaji ? romaji[index].map { $0.map(\.text).joined(separator: " ") } : nil)
                }
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 40)
        }
        .mask(fade)
    }

    private func message(_ text: String, systemImage: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage).font(.largeTitle)
            Text(text).font(.headline)
        }
        .foregroundStyle(.white.opacity(0.6))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var fade: some View {
        LinearGradient(stops: [
            .init(color: .clear, location: 0),
            .init(color: .black, location: 0.1),
            .init(color: .black, location: 0.85),
            .init(color: .clear, location: 1),
        ], startPoint: .top, endPoint: .bottom)
    }
}

/// The synced lyrics column. Equatable on what it shows (not the callbacks), so scrolling by hand
/// or a position tick that doesn't change the current line skips it entirely.
private struct LyricColumn: View, Equatable {
    let lines: [LyricLine]
    let romaji: [Int: [Romaji.Piece]]
    let romajiVersion: Int
    /// UtaTime's translation by line id (empty when off); changes with romajiVersion.
    let translations: [Int: String]
    let translationsOn: Bool
    let active: Int
    let browsing: Bool
    /// Playback position (with any timing lead), used by the current line and interludes only.
    let position: Double
    /// Performance test: off draws the current line plainly, without the word sweep.
    var sweeps = true
    let onSeek: (Double) -> Void

    static let spacing: CGFloat = 38

    static func == (a: LyricColumn, b: LyricColumn) -> Bool {
        a.active == b.active && a.browsing == b.browsing && a.position == b.position && a.romajiVersion == b.romajiVersion
            && a.translationsOn == b.translationsOn
            && a.sweeps == b.sweeps
            && a.lines.count == b.lines.count && a.lines.first?.time == b.lines.first?.time
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Self.spacing) {
            ForEach(lines) { line in
                let isActive = line.id == active
                let usesClock = isActive || line.text == "♪"
                LyricRow(line: line,
                         romaji: romaji[line.id],
                         translation: translations[line.id],
                         isActive: isActive,
                         sweeps: sweeps,
                         distance: active < 0 ? 1 : abs(line.id - active),
                         browsing: browsing,
                         position: usesClock ? position : 0,
                         next: line.id + 1 < lines.count ? lines[line.id + 1].time : nil,
                         onTap: { onSeek(line.time) })
                    .equatable()
                    .id(line.id)
            }
        }
        .scrollTargetLayout()
    }
}

/// One line of synced lyrics in the column. Equatable on what it shows, so SwiftUI skips it when
/// nothing about it changed (the callbacks don't count).
private struct LyricRow: View, Equatable {
    let line: LyricLine
    let romaji: [Romaji.Piece]?
    /// Not synced: shown under the line as it is.
    let translation: String?
    let isActive: Bool
    var sweeps = true
    let distance: Int
    let browsing: Bool
    let position: Double
    let next: Double?
    let onTap: () -> Void

    static func == (a: LyricRow, b: LyricRow) -> Bool {
        a.line.id == b.line.id && a.isActive == b.isActive && a.sweeps == b.sweeps && a.distance == b.distance && a.browsing == b.browsing
            && a.position == b.position && a.romaji == b.romaji && a.translation == b.translation
            && a.next == b.next && a.line == b.line
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            content
            if let translation {
                // Dimmed with its line, like the romaji.
                Text(translation).font(LyricsFont.translation).opacity(0.7)
            }
        }
            // Full height whatever the column's size, so long lines wrap instead of being cut off.
            .fixedSize(horizontal: false, vertical: true)
            // No per-line blur: each one is an extra offscreen render, redone on every frame the
            // lines move. Lines further from the current one just fade a little more.
            .foregroundStyle(.white.opacity(isActive ? 1 : (browsing ? 0.45 : max(0.32 - Double(max(distance - 2, 0)) * 0.03, 0.2))))
            .scaleEffect(isActive ? 1 : 0.97, anchor: .leading)
            .animation(.easeInOut(duration: 0.6), value: isActive)
            .animation(.easeOut(duration: 0.3), value: browsing)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: onTap)
            .lyricCopyPopover(text: line.text, romaji: romaji.map { $0.map(\.text).joined(separator: " ") })
    }

    @ViewBuilder
    private var content: some View {
        if line.text == "♪", line.words.isEmpty {
            InterludeDots(start: line.time, end: next ?? line.time + 8, position: position, isActive: isActive)
        } else if !line.words.isEmpty {
            // The same view whether current or not, so a line that stops being current just dims
            // where it is, instead of a copy fading out behind the scrolling lines.
            WordByWordLine(line: line, romaji: romaji, position: position, isActive: isActive && sweeps)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text(line.text).font(LyricsFont.line)
                if let romaji { Text(romaji.map(\.text).joined(separator: " ")).font(LyricsFont.romaji) }
            }
        }
    }
}

/// An instrumental break, shown as three dots like Apple Music: still, and on the current line
/// they light up one after another across the break, fading in like sung words.
private struct InterludeDots: View {
    let start: Double
    let end: Double
    let position: Double
    let isActive: Bool

    var body: some View {
        let progress = min(max((position - start) / max(end - start, 0.1), 0), 1)
        HStack(spacing: 10) {
            ForEach(0..<3, id: \.self) { index in
                let fill = isActive ? min(max(progress * 3 - Double(index), 0), 1) : 0
                Circle()
                    .opacity(isActive ? 0.65 + 0.35 * fill : 1)
                    .frame(width: 12, height: 12)
            }
        }
        .animation(.linear(duration: 0.25), value: progress)
        .frame(height: 38, alignment: .leading)
    }
}

enum LyricsFont {
    // Close to Apple Music's: big lines, romaji and translation bold under them, roomy gaps.
    static let line = Font.system(size: 33, weight: .bold)
    static let romaji = Font.system(size: 21, weight: .bold)
    static let translation = Font.system(size: 17, weight: .semibold)
}

/// One line lighting up word by word, the way Apple Music does: a soft-edged sweep runs left to
/// right through each word from when it starts to when it ends, at constant speed. As the sweep
/// passes, each character eases up a little, so the line rises in one smooth wave rather than
/// word by word. Romaji under the line sweeps across the whole line's time.
///
/// The playback position arrives about five times a second. Between updates the time is carried
/// forward on the clock, and each update is blended in rather than jumped to, so the sweep never
/// stutters backwards; a pause stops it within a fraction of a second.
private struct WordByWordLine: View {
    let line: LyricLine
    let romaji: [Romaji.Piece]?
    let position: Double
    /// Only the current line sweeps; others draw plainly (and don't redraw every frame).
    let isActive: Bool

    private struct Anchor {
        var position: Double
        var at: Date
    }

    @State private var anchor = Anchor(position: 0, at: .distantPast)

    var body: some View {
        TimelineView(.animation(paused: !isActive)) { context in
            let now = estimate(at: context.date)
            VStack(alignment: .leading, spacing: 6) {
                // Lines that aren't current are plain text: no per-word pieces to build when they redraw.
                (isActive ? words : Text(line.text)).font(LyricsFont.line)
                    .textRenderer(WordSweepRenderer(now: now, isActive: isActive))
                if let romaji {
                    (isActive ? romajiText(romaji) : Text(romaji.map(\.text).joined(separator: " ")))
                        .font(LyricsFont.romaji)
                        .textRenderer(WordSweepRenderer(now: now, isActive: isActive))
                }
            }
        }
        .onAppear { anchor = Anchor(position: position, at: Date()) }
        .onChange(of: isActive) { _, active in
            if active { anchor = Anchor(position: position, at: Date()) }
        }
        .onChange(of: position) { _, newValue in
            let date = Date()
            let predicted = estimate(at: date)
            // Small differences are eased in; a seek or a stall jumps straight there.
            let blended = abs(newValue - predicted) < 0.3 ? predicted + (newValue - predicted) * 0.3 : newValue
            anchor = Anchor(position: blended, at: date)
        }
    }

    private func estimate(at date: Date) -> Double {
        anchor.position + min(max(date.timeIntervalSince(anchor.at), 0), 0.4)
    }

    /// When each word is sung. A known end (from the lyrics) is used as is; otherwise a word runs
    /// until the next one starts, but no longer than a second, so a pause after it doesn't stretch it.
    private func timing(_ index: Int) -> (start: Double, end: Double, known: Bool) {
        let words = line.words
        let word = words[index]
        let knownEnd = word.end ?? (index == words.count - 1 ? line.wordsEnd : nil)
        let next = index + 1 < words.count ? words[index + 1].time : word.time + 1
        let end = knownEnd ?? min(next, word.time + 1)
        return (word.time, max(end, word.time + 0.05), knownEnd != nil)
    }

    /// When the character at this point of the line (UTF-16 offset) is sung: its word's time,
    /// shared out evenly across the word's characters.
    private func time(at offset: Int) -> Double {
        var start = 0
        for index in line.words.indices {
            let length = line.words[index].text.utf16.count
            if offset < start + length || index == line.words.count - 1 {
                let time = timing(index)
                let share = length > 0 ? Double(min(max(offset - start, 0), length)) / Double(length) : 0
                return time.start + (time.end - time.start) * share
            }
            start += length
        }
        return line.time
    }

    /// Each romaji word lights up over the same time as the characters it reads.
    private func romajiText(_ pieces: [Romaji.Piece]) -> Text {
        var result = Text("")
        for (index, piece) in pieces.enumerated() {
            if index > 0 { result = result + Text(" ") }
            let start = time(at: piece.location)
            let end = time(at: piece.location + piece.length)
            result = result + Text(piece.text)
                .customAttribute(WordSweep(index: index, start: start, span: max(end - start, 0.05)))
        }
        return result
    }

    private var words: Text {
        var result = Text("")
        for index in line.words.indices {
            let word = line.words[index]
            let time = timing(index)
            result = result + Text(word.text)
                .customAttribute(WordSweep(index: index, start: time.start, span: time.end - time.start))
        }
        return result
    }
}

/// When a word is sung. `index` keeps neighbouring words from merging into one run.
private struct WordSweep: TextAttribute {
    var index: Int
    var start: Double
    var span: Double
}

/// Draws each character dimmed, then the sung part over it at full brightness through a mask
/// whose soft edge moves left to right. Each character rises as the sweep passes it, easing in
/// over half a second, so the whole line lifts in one continuous wave.
private struct WordSweepRenderer: TextRenderer {
    let now: Double
    var isActive = true

    /// Unsung words on the current line: dimmed, but less than other lines (as in Apple Music),
    /// so the line reads as current straight away.
    static let dimmed = 0.65
    /// How far sung text has risen, in points.
    static let lift: CGFloat = 2.5
    /// How long a character takes to rise once the sweep reaches it, in seconds.
    static let riseDuration = 0.9
    /// Characters either side whose timings are averaged for the rise, to even out bursts.
    static let riseSmoothing = 3

    /// Room for the rise to draw past the text's top edge.
    var displayPadding: EdgeInsets { EdgeInsets(top: 6, leading: 2, bottom: 2, trailing: 2) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        guard isActive else {
            for line in layout { context.draw(line) }
            return
        }
        // The rise follows the highlight: each character lifts as the sweep reaches it, but with
        // its timing averaged with its neighbours', so a burst of quick words rolls up as one
        // even wave instead of popping.
        //
        // A word can come in several runs: when it wraps onto the next row (a merged line's part
        // with no word timings is one long word), or where the font changes inside it. Its time is
        // shared across its runs in order by width, so the next row only starts once the row
        // before it is sung, instead of every row sweeping at once.
        var wordWidth: [Int: CGFloat] = [:]
        var runBefore: [CGFloat] = []  // Width of the same word's runs before each run, in order.
        for line in layout {
            for run in line {
                guard let sweep = run[WordSweep.self] else {
                    runBefore.append(0)
                    continue
                }
                runBefore.append(wordWidth[sweep.index, default: 0])
                wordWidth[sweep.index, default: 0] += run.typographicBounds.rect.width
            }
        }
        var reached: [Double] = []
        var runIndex = 0
        for line in layout {
            for run in line {
                let sweep = run[WordSweep.self]
                let bounds = run.typographicBounds.rect
                let before = runBefore[runIndex]
                runIndex += 1
                for slice in run {
                    guard let sweep else {
                        reached.append(reached.last ?? now)
                        continue
                    }
                    let glyph = slice.typographicBounds.rect
                    let total = wordWidth[sweep.index, default: 0]
                    let share = total > 0 ? Double((before + glyph.midX - bounds.minX) / total) : 0
                    reached.append(sweep.start + share * sweep.span)
                }
            }
        }
        let smoothed = reached.indices.map { index -> Double in
            let window = reached[max(index - Self.riseSmoothing, 0)...min(index + Self.riseSmoothing, reached.count - 1)]
            return window.reduce(0, +) / Double(window.count)
        }
        var glyphIndex = 0
        runIndex = 0

        for line in layout {
            for run in line {
                let before = runBefore[runIndex]
                runIndex += 1
                guard let sweep = run[WordSweep.self] else {
                    glyphIndex += run.count
                    context.draw(run)
                    continue
                }
                let bounds = run.typographicBounds.rect
                let wordProgress = min(max((now - sweep.start) / max(sweep.span, 0.05), 0), 1)
                // This run's own share of the word: it starts once the runs before it are done.
                let total = wordWidth[sweep.index, default: 0]
                let progress = total > 0 && bounds.width > 0
                    ? min(max((Double(total) * wordProgress - Double(before)) / Double(bounds.width), 0), 1)
                    : wordProgress
                let word = context

                // The sweep's soft leading edge, in this run's coordinates.
                let edge = max(bounds.height * 0.45, 6)
                let front = bounds.minX + (bounds.width + edge) * progress
                let litMask: (inout GraphicsContext) -> Void = { layer in
                    let left = bounds.minX - edge
                    layer.clipToLayer { mask in
                        let area = CGRect(x: left - 20, y: bounds.minY - bounds.height, width: max(front - left + 20, 0),
                                          height: bounds.height * 3)
                        mask.fill(Path(area), with: .linearGradient(Gradient(colors: [.white, .white.opacity(0)]),
                                                                    startPoint: CGPoint(x: max(front - edge, left), y: 0),
                                                                    endPoint: CGPoint(x: front, y: 0)))
                    }
                }

                for slice in run {
                    let glyph = slice.typographicBounds.rect
                    // How far this character has risen: an even ease centred on when the
                    // (smoothed) sweep reaches it.
                    let reach = glyphIndex < smoothed.count ? smoothed[glyphIndex] : now
                    glyphIndex += 1
                    let t = min(max((now - reach) / Self.riseDuration + 0.5, 0), 1)
                    let risen = 0.5 - 0.5 * cos(.pi * t)

                    var character = word
                    character.translateBy(x: 0, y: -Self.lift * CGFloat(risen))

                    // Characters the sweep has fully passed are simply lit, and ones it hasn't
                    // reached simply dim; only the one or two under its soft edge need the
                    // (costly) mask, which keeps each frame cheap.
                    let fullyLit = progress >= 1 || front - edge >= glyph.maxX
                    let unlit = progress <= 0 || front <= glyph.minX
                    if !fullyLit {
                        var dim = character
                        dim.opacity = Self.dimmed
                        dim.draw(slice)
                    }
                    guard !unlit else { continue }

                    var lit = character
                    if !fullyLit { litMask(&lit) }
                    lit.draw(slice)
                }
            }
        }
    }
}

/// Turns off the rubber-band stretch at the ends of the scroll view it sits behind, so the lyrics
/// stop dead at their first and last lines. (SwiftUI has no setting for this; it finds the
/// underlying UIScrollView.)
private struct ScrollBounceDisabler: UIViewRepresentable {
    func makeUIView(context: Context) -> Finder { Finder() }
    func updateUIView(_ view: Finder, context: Context) { view.apply() }

    final class Finder: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            apply()
        }

        func apply() {
            DispatchQueue.main.async { [weak self] in
                var view = self?.superview
                while let current = view {
                    if let scrollView = current as? UIScrollView {
                        scrollView.bounces = false
                        return
                    }
                    // The scroll view may be a sibling higher up rather than a direct ancestor.
                    if let scrollView = current.subviews.first(where: { $0 is UIScrollView }) as? UIScrollView {
                        scrollView.bounces = false
                        return
                    }
                    view = current.superview
                }
            }
        }
    }
}

/// Holding a lyric line opens it in a bubble with Copy (and Copy Romaji when it has romaji).
private struct LyricCopyPopover: ViewModifier {
    let text: String
    let romaji: String?
    @State private var shown = false

    private var copyable: Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && trimmed != "♪"
    }

    func body(content: Content) -> some View {
        content
            .onLongPressGesture(minimumDuration: 0.4) {
                guard copyable else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                shown = true
            }
            .popover(isPresented: $shown, attachmentAnchor: .rect(.bounds), arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(text).font(.body.weight(.semibold))
                        if let romaji, !romaji.isEmpty {
                            Text(romaji).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    Divider()
                    copyButton("Copy", value: text)
                    if let romaji, !romaji.isEmpty {
                        Divider()
                        copyButton("Copy Romaji", value: romaji)
                    }
                }
                .frame(width: 300)
                .presentationCompactAdaptation(.popover)
            }
    }

    private func copyButton(_ title: String, value: String) -> some View {
        Button {
            UIPasteboard.general.string = value
            shown = false
        } label: {
            Label {
                Text(title)
            } icon: {
                Image(systemName: "doc.on.doc").frame(width: 26)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension View {
    func lyricCopyPopover(text: String, romaji: String?) -> some View {
        modifier(LyricCopyPopover(text: text, romaji: romaji))
    }
}

/// The lyrics' source line, passed up to the player to show under the scrub bar.
struct LyricsCredit: Equatable {
    var text: String
    /// Which load of the lyrics this is from; the lines only change with it, so comparing it
    /// stands in for comparing every line (done each time the lyrics redraw).
    var load: UUID
    /// The song's lyric lines when it's Japanese (romaji and translations apply), to match a
    /// translation picked on LyricsTranslate against; empty otherwise.
    var japaneseLines: [String]
    /// Where the translation shown came from, if there is one.
    var translationSource: String?

    static func == (a: Self, b: Self) -> Bool {
        a.load == b.load && a.text == b.text && a.translationSource == b.translationSource
            && a.japaneseLines.count == b.japaneseLines.count
    }
}

struct LyricsCreditKey: PreferenceKey {
    static let defaultValue: LyricsCredit? = nil
    static func reduce(value: inout LyricsCredit?, nextValue: () -> LyricsCredit?) { value = nextValue() ?? value }
}
