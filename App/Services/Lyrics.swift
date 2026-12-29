import Foundation
import SoulseekKit

struct LyricLine: Identifiable, Hashable {
    let id: Int
    let time: Double
    let text: String
    /// Word timings (enhanced LRC), when the lyrics have them; empty for line-synced lyrics.
    var words: [LyricWord] = []
    /// When the last word ends, if the lyrics say so.
    var wordsEnd: Double? = nil
}

/// One timed piece of a line: a word or syllable, with any spaces that follow it.
struct LyricWord: Hashable {
    let time: Double
    var text: String
    /// When it stops being sung, if the lyrics say (an empty <mm:ss.xx> tag after it).
    var end: Double? = nil
}

enum Lyrics: Equatable {
    case synced([LyricLine])
    case plain([String])
    case instrumental
    case notFound
}

/// Where the lyrics on screen came from.
enum LyricsOrigin {
    case file, lrclib
}

/// Online lyrics sources.
/// In the order their lyrics are preferred (see `ranked` in `lyrics(…)`).
enum LyricsSource: String, CaseIterable {
    case musixmatch = "Musixmatch"
    case petit = "PetitLyrics"
    case lrclib = "LRCLIB"
}

/// Where a song's translation comes from, when picked by hand (automatic: UtaTime's, else
/// Musixmatch's, else one picked on LyricsTranslate).
enum TranslationSource: String, CaseIterable {
    case musixmatch = "Musixmatch"
    case utaTime = "UtaTime"
    case lyricsTranslate = "LyricsTranslate"
}

/// Where a song's romaji comes from, when picked by hand (automatic: UtaTime's, with Musixmatch's
/// for lines it lacks, and this app's own reading for the rest).
enum RomajiSource: String, CaseIterable {
    case musixmatch = "Musixmatch"
    case utaTime = "UtaTime"
    /// This app's own reading only.
    case reading = "App Reading"
    /// A transliteration you picked on LyricsTranslate (saved per song).
    case lyricsTranslate = "LyricsTranslate"
}

/// A translation you picked by hand on LyricsTranslate, kept apart from the looked-up romaji so
/// Search Lyrics Again doesn't lose it. Used only when no site had a translation.
struct ManualTranslation: Codable {
    /// By `UtaTime.lineID`.
    var translation: [String: String]
    var continues: Set<String>
    var source: String
    /// The page's own lines, so the translation is lined up again with the lyrics each time
    /// (matching gets better, and the lyrics can change). Missing on ones saved before.
    var japanese: [String]? = nil
    var translated: [String]? = nil
}

/// Where one source's lookup stands, for the loading screen.
enum LyricsSourceStatus: Equatable {
    case checking, found, nothing, failed
}

/// Romaji written by people for a song, and where it came from.
struct HumanRomaji: Codable, Equatable {
    enum UtaTimeCheck: String, Codable {
        /// Musixmatch had romaji for every line, so UtaTime wasn't needed.
        case notNeeded
        case found
        case notFound
        /// Offline, timed out or blocked: asked again next time.
        case unreachable
    }

    var lines: [String: String] = [:]
    /// An English translation by line (`UtaTime.lineID`): UtaTime's, else Musixmatch's.
    var translation: [String: String] = [:]
    /// "UtaTime", "Musixmatch" or "LyricsTranslate", when there's a translation.
    var translationSource: String?
    /// Lines that go on into the next one within one of UtaTime's lines (by `Musixmatch.key`).
    var continues: Set<String> = []
    var fromMusixmatch = false
    /// Whether some lines' romaji came from UtaTime.
    var romajiFromUtaTime = false
    /// Whether the romaji is a transliteration you picked on LyricsTranslate.
    var romajiFromLyricsTranslate = false
    var utaTime: UtaTimeCheck = .notNeeded
    /// Which lyrics this was made for (`fingerprint(_:)`), so a saved result for other lyrics
    /// (picked by hand, imported, looked up again) is never used.
    var linesFingerprint: String?

    static func fingerprint(_ lines: [String]) -> String {
        MD5.hex(lines.map(Musixmatch.key).joined(separator: "\n"))
    }
}

extension Array where Element == LyricsSource {
    /// "LRCLIB, PetitLyrics and Musixmatch".
    var spoken: String {
        ListFormatter.localizedString(byJoining: map(\.rawValue))
    }
}

/// Per-song lyrics choices from the player's ••• menu: which online source to use, and how far to
/// shift the timing when the lyrics run ahead of or behind the song.
@MainActor
final class LyricsPreferences: ObservableObject {
    static let shared = LyricsPreferences()

    /// Seconds the lyrics are moved earlier (positive) or later (negative), by song id.
    @Published private(set) var offsets: [String: Double]
    @Published private(set) var sources: [String: String]
    @Published private(set) var translationSources: [String: String]
    @Published private(set) var romajiSources: [String: String] = [:]

    private init() {
        offsets = UserDefaults.standard.dictionary(forKey: "lyrics.offsets") as? [String: Double] ?? [:]
        sources = UserDefaults.standard.dictionary(forKey: "lyrics.sources") as? [String: String] ?? [:]
        translationSources = UserDefaults.standard.dictionary(forKey: "lyrics.translationSources") as? [String: String] ?? [:]
        romajiSources = UserDefaults.standard.dictionary(forKey: "lyrics.romajiSources") as? [String: String] ?? [:]
    }

    /// The romaji source picked for this song; nil means automatic.
    func romajiSource(for id: String) -> RomajiSource? {
        romajiSources[id].flatMap(RomajiSource.init(rawValue:))
    }

    func setRomajiSource(_ source: RomajiSource?, for id: String) {
        romajiSources[id] = source?.rawValue
        UserDefaults.standard.set(romajiSources, forKey: "lyrics.romajiSources")
    }

    /// The translation source picked for this song; nil means automatic.
    func translationSource(for id: String) -> TranslationSource? {
        translationSources[id].flatMap(TranslationSource.init(rawValue:))
    }

    func setTranslationSource(_ source: TranslationSource?, for id: String) {
        translationSources[id] = source?.rawValue
        UserDefaults.standard.set(translationSources, forKey: "lyrics.translationSources")
    }

    func offset(for id: String) -> Double { offsets[id] ?? 0 }

    func setOffset(_ value: Double, for id: String) {
        let rounded = (value * 10).rounded() / 10
        offsets[id] = abs(rounded) < 0.05 ? nil : min(max(rounded, -30), 30)
        UserDefaults.standard.set(offsets, forKey: "lyrics.offsets")
    }

    /// The source picked for this song; nil means automatic (the best of all of them).
    func source(for id: String) -> LyricsSource? { sources[id].flatMap(LyricsSource.init(rawValue:)) }

    func setSource(_ source: LyricsSource?, for id: String) {
        sources[id] = source?.rawValue
        UserDefaults.standard.set(sources, forKey: "lyrics.sources")
    }
}

/// Lyrics from a .lrc file next to the song if there is one, otherwise the best of the online
/// sources: LRCLIB (lrclib.net: free, no API key, mostly line-synced) and PetitLyrics (often
/// word-synced). Whatever is used is saved next to the song as a .lrc (marked as fetched), so it
/// works offline after.
/// Songs no source has are remembered for a few days.
actor LyricsService {
    static let shared = LyricsService()

    private struct Entry: Codable {
        var syncedLyrics: String?
        var plainLyrics: String?
        var instrumental: Bool?
        var duration: Double?
    }

    private struct Stored: Codable {
        var entry: Entry?
        var fetched: Date
    }

    private let directory: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// A sidecar .lrc (or plain text saved as .lrc) next to the song.
    nonisolated static func localLyrics(at url: URL) -> Lyrics? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let text = Self.text(from: data).replacingOccurrences(of: "\u{FEFF}", with: "")
        let synced = parseLRC(text)
        if !synced.isEmpty { return .synced(synced) }
        // No timestamps: show it as plain text, minus LRC tags like [ar:…].
        let lines = text.components(separatedBy: .newlines)
            .filter { !($0.hasPrefix("[") && $0.hasSuffix("]")) }
        let trimmed = lines.drop(while: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
        return trimmed.isEmpty ? nil : .plain(Array(trimmed))
    }

    /// A .lrc file's text. Most are UTF-8, but Japanese ones are often Shift JIS (or EUC-JP), and
    /// some are UTF-16 or Western Windows files.
    nonisolated static func text(from data: Data) -> String {
        if let text = String(data: data, encoding: .utf8) { return text }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) { return text }
        // Text read as the wrong one of the two is full of half-width katakana, or has no kana.
        let windowsJapanese = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.dosJapanese.rawValue)))
        let japanese = [windowsJapanese, .japaneseEUC].compactMap { String(data: data, encoding: $0) }
            .filter { $0.unicodeScalars.contains { (0x3041...0x30FA).contains($0.value) } }
            .map { text in (text, text.unicodeScalars.lazy.filter { (0xFF61...0xFF9F).contains($0.value) }.count) }
        if let best = japanese.min(by: { $0.1 < $1.1 }) { return best.0 }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    /// First line of a .lrc this app saved after fetching it, so it can tell those from files you added.
    nonisolated static let fetchedMarker = "[re:colon3o"

    /// What one source came back with.
    private enum Outcome {
        case found(Lyrics, lrc: String?, entry: Entry?)
        case none
        case failed
    }

    /// nil means a lookup failed (offline, server error) and nothing was found elsewhere, so the
    /// caller can offer a retry. `saveTo` is where found lyrics are kept as a .lrc; `onProgress`
    /// hears how each source's lookup stands.
    ///
    /// All sources are asked at once and the best answer wins, Musixmatch first at each level:
    /// word-synced (Musixmatch, PetitLyrics), then line-synced (Musixmatch, LRCLIB, PetitLyrics),
    /// then plain text. It's saved, so this only happens once per song.
    ///
    /// `only` asks just that source (picked by hand for this song); its misses aren't remembered,
    /// so going back to automatic searches everywhere again.
    func lyrics(title: String, artist: String, album: String?, duration: Double, cacheKey: String,
                saveTo lrcFile: URL? = nil, only: LyricsSource? = nil,
                onProgress: @escaping @MainActor ([LyricsSource: LyricsSourceStatus]) -> Void = { _ in }) async -> Lyrics? {
        let file = directory.appendingPathComponent(MD5.hex(cacheKey) + ".json")
        if only == nil, let data = try? Data(contentsOf: file), let stored = try? JSONDecoder().decode(Stored.self, from: data) {
            // Misses are retried after a few days in case someone has added the song since.
            if stored.entry != nil || Date().timeIntervalSince(stored.fetched) < 3 * 86_400 {
                return Self.lyrics(from: stored.entry)
            }
        }
        guard AppSettings.lyricsLookupEnabled else { return .notFound }

        let asked = only.map { [$0] } ?? LyricsSource.allCases
        var progress = Dictionary(uniqueKeysWithValues: asked.map { ($0, LyricsSourceStatus.checking) })
        await onProgress(progress)
        var outcomes: [LyricsSource: Outcome] = [:]
        await withTaskGroup(of: (LyricsSource, Outcome).self) { group in
            for source in asked {
                group.addTask {
                    (source, await self.ask(source, title: title, artist: artist, album: album, duration: duration, cacheKey: cacheKey))
                }
            }
            for await (source, outcome) in group {
                outcomes[source] = outcome
                switch outcome {
                case .found: progress[source] = .found
                case .none: progress[source] = .nothing
                case .failed: progress[source] = .failed
                }
                await onProgress(progress)
            }
        }

        // Best first.
        let ranked: [(LyricsSource, (Lyrics) -> Bool)] = [
            (.musixmatch, Self.wordSynced),
            (.petit, Self.wordSynced),
            (.musixmatch, Self.lineSynced),
            (.lrclib, Self.lineSynced),
            (.petit, Self.lineSynced),
            (.musixmatch, Self.plain),
            (.lrclib, Self.plain),
            (.petit, Self.plain),
            (.musixmatch, { $0 == .instrumental }),
            (.lrclib, { $0 == .instrumental }),
        ]
        for (source, accepts) in ranked {
            guard case let .found(lyrics, lrc, entry)? = outcomes[source], accepts(lyrics) else { continue }
            if let lrc {
                save(lrc, from: source, to: lrcFile)
            } else if let entry, only == nil {
                remember(entry, in: file)  // Instrumental: nothing to save as a file.
            }
            return lyrics
        }
        if outcomes.values.contains(where: { if case .failed = $0 { return true }; return false }) { return nil }
        if only == nil { remember(nil, in: file) }
        return .notFound
    }

    private static func wordSynced(_ lyrics: Lyrics) -> Bool {
        if case let .synced(lines) = lyrics { return lines.contains { !$0.words.isEmpty } }
        return false
    }
    private static func lineSynced(_ lyrics: Lyrics) -> Bool { if case .synced = lyrics { return true }; return false }
    private static func plain(_ lyrics: Lyrics) -> Bool { if case .plain = lyrics { return true }; return false }

    private func ask(_ source: LyricsSource, title: String, artist: String, album: String?, duration: Double,
                     cacheKey: String) async -> Outcome {
        do {
            switch source {
            case .lrclib:
                guard let entry = try await fetch(title: title, artist: artist, album: album, duration: duration) else { return .none }
                let found = Self.lyrics(from: entry)
                if found == .notFound { return .none }
                return .found(found, lrc: entry.syncedLyrics?.nonEmpty ?? entry.plainLyrics?.nonEmpty, entry: entry)
            case .petit:
                guard let result = try await PetitLyrics.fetch(title: title, artist: artist) else { return .none }
                return .found(result.lyrics, lrc: result.lrc, entry: nil)
            case .musixmatch:
                guard let result = try await Musixmatch.shared.fetch(title: title, artist: artist, album: album, duration: duration)
                else {
                    musixmatchRomaji[cacheKey] = Musixmatch.Written()
                    return .none
                }
                // Its romanization is used whichever source's lyrics are shown (matched by line).
                // (Kept only briefly: cleared if it builds up from songs that never ask for romaji.)
                if musixmatchRomaji.count > 50 { musixmatchRomaji.removeAll() }
                musixmatchRomaji[cacheKey] = result.written
                return .found(result.lyrics, lrc: result.lrc, entry: nil)
            }
        } catch {
            Diagnostics.shared.log("Lyrics: \(source.rawValue) failed for \(artist) – \(title): \(error.localizedDescription)",
                                   category: "lyrics")
            return .failed
        }
    }

    // MARK: Romanization

    private func romanizationFile(_ cacheKey: String) -> URL {
        // "-romaji5": saved since UtaTime was added (and fixed), so songs looked up before get UtaTime too.
        // "-romaji11": Musixmatch's romaji and translation used as they are when it has both.
        // "-romaji12": lines only marked as carrying on when the next line really does.
        // "-romaji13": a partial Musixmatch translation gives way to a fuller one.
        // "-romaji15": UtaTime first for romaji and translation, Musixmatch filling in.
        // "-romaji16": lines written a little differently from UtaTime's still matched (closest fit).
        // "-romaji17": Musixmatch's "kun" for a 君 on its own read "kimi".
        // "-romaji18": a line ending in a repeated phrase (見たいだけ 見たいだけ) matched without it.
        directory.appendingPathComponent(MD5.hex(cacheKey) + "-romaji18.json")
    }

    private var removedOldRomanizationFiles = false

    /// Saved romaji from before the current format ("-romaji.json" up to "-romaji17.json"), once.
    private func removeOldRomanizationFiles() {
        guard !removedOldRomanizationFiles else { return }
        removedOldRomanizationFiles = true
        let folder = directory
        Task.detached(priority: .background) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            let old = (try? NSRegularExpression(pattern: #"-romaji([1-9]|1[0-7])?\.json$"#))
            var removed = 0
            for name in names where old?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil {
                if (try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))) != nil { removed += 1 }
            }
            if removed > 0 { Diagnostics.shared.log("Lyrics: removed \(removed) old romaji files", category: "lyrics") }
        }
    }

    /// Lookups under way, by song and lyrics, so two at once for the same lyrics share one.
    private var romajiLookups: [String: Task<(HumanRomaji, Bool), Never>] = [:]
    /// Bumped by Search Lyrics Again (and lyrics picked by hand), so a lookup that was already
    /// under way for the old lyrics doesn't save its result over the new ones.
    private var romajiGeneration: [String: Int] = [:]
    /// Musixmatch's romaji and translation from fetching the lyrics just now, so it isn't asked twice.
    private var musixmatchRomaji: [String: Musixmatch.Written] = [:]

    /// Romaji written by people, by line (`Musixmatch.key`), for a song's lyrics: Musixmatch's,
    /// with UtaTime's for the lines Musixmatch doesn't have. Looked up once and kept (Search
    /// Lyrics Again looks again); only a lookup that couldn't reach a site is tried again.
    func romanized(cacheKey: String, title: String, artist: String, album: String?, duration: Double,
                   lines: [String], translationFrom pick: TranslationSource? = nil,
                   romajiFrom romajiPick: RomajiSource? = nil) async -> HumanRomaji {
        var result = await lookedUpRomanized(cacheKey: cacheKey, title: title, artist: artist, album: album,
                                             duration: duration, lines: lines, pick: pick == .lyricsTranslate ? nil : pick,
                                             romajiPick: romajiPick == .lyricsTranslate ? nil : romajiPick)
        // A transliteration picked on LyricsTranslate: its lines replace the looked-up ones (the
        // rest keep them).
        if romajiPick == .lyricsTranslate, let data = try? Data(contentsOf: manualRomajiFile(cacheKey)),
           let manual = try? JSONDecoder().decode([String: String].self, from: data) {
            let keys = Set(lines.map(Musixmatch.key))
            let fitting = manual.filter { keys.contains($0.key) }
            if !fitting.isEmpty {
                result.lines.merge(fitting) { _, picked in picked }
                result.romajiFromLyricsTranslate = true
            }
        }
        // LyricsTranslate picked for this song, or no site had a translation: the one you picked
        // there, if it fits these lyrics.
        let sung = max(lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0 != "♪" }.count, 1)
        let partial = Double(result.translation.count) / Double(sung) < 0.8
        if pick == .lyricsTranslate || (pick == nil && partial), let data = try? Data(contentsOf: manualTranslationFile(cacheKey)),
           var manual = try? JSONDecoder().decode(ManualTranslation.self, from: data) {
            if let japanese = manual.japanese, let translated = manual.translated, japanese.count == translated.count {
                let again = UtaTime.lineUp(japanese: japanese, translation: translated, to: lines)
                manual.translation = again.translation
                manual.continues = again.continues
            }
            let ids = Set(lines.enumerated().map { UtaTime.lineID($0.offset, $0.element) })
            let fitting = manual.translation.filter { ids.contains($0.key) }
            if pick == .lyricsTranslate || fitting.count > result.translation.count {
                result.translation = fitting
                result.continues = manual.continues.intersection(ids)
                result.translationSource = fitting.isEmpty ? nil : manual.source
            }
        }
        return result
    }

    /// Keeps a translation picked by hand for a song (replacing an earlier one).
    func saveTranslation(_ translation: ManualTranslation, cacheKey: String) {
        if let data = try? JSONEncoder().encode(translation) {
            try? data.write(to: manualTranslationFile(cacheKey), options: .atomic)
        }
        Diagnostics.shared.log("Lyrics: saved a \(translation.source) translation (\(translation.translation.count) lines)",
                               category: "lyrics")
    }

    /// Keeps a transliteration picked by hand for a song (by original line), replacing an earlier one.
    func saveRomaji(_ romaji: [String: String], cacheKey: String) {
        if let data = try? JSONEncoder().encode(romaji) {
            try? data.write(to: manualRomajiFile(cacheKey), options: .atomic)
        }
        Diagnostics.shared.log("Lyrics: saved a LyricsTranslate transliteration (\(romaji.count) lines)", category: "lyrics")
    }

    private func manualRomajiFile(_ cacheKey: String) -> URL {
        directory.appendingPathComponent(MD5.hex(cacheKey) + "-transliteration.json")
    }

    private func manualTranslationFile(_ cacheKey: String) -> URL {
        directory.appendingPathComponent(MD5.hex(cacheKey) + "-translation.json")
    }

    private func lookedUpRomanized(cacheKey: String, title: String, artist: String, album: String?, duration: Double,
                                   lines: [String], pick: TranslationSource?, romajiPick: RomajiSource?) async -> HumanRomaji {
        removeOldRomanizationFiles()
        // The romaji and translation picked are part of what's saved, so changing them looks again.
        // (So is how Musixmatch's is lined up: "-m2" since it's matched as one run of text, so a
        // song saved with the old line-by-line matching is looked up again once.)
        let fingerprint = HumanRomaji.fingerprint(lines) + "-" + (pick?.rawValue ?? "auto") + "-" + (romajiPick?.rawValue ?? "auto") + "-m2"
        if let data = try? Data(contentsOf: romanizationFile(cacheKey)),
           let stored = try? JSONDecoder().decode(HumanRomaji.self, from: data),
           stored.linesFingerprint == fingerprint {
            return stored
        }
        guard AppSettings.lyricsLookupEnabled else { return HumanRomaji() }
        let lookupKey = cacheKey + "#" + fingerprint
        if let running = romajiLookups[lookupKey] { return await running.value.0 }
        let known = musixmatchRomaji.removeValue(forKey: cacheKey)
        let generation = romajiGeneration[cacheKey, default: 0]
        // Its own task, so leaving or refreshing the lyrics doesn't cancel the lookup halfway.
        let lookup = Task.detached(priority: .utility) {
            await Self.lookUpRomanized(title: title, artist: artist, album: album, duration: duration, lines: lines,
                                       musixmatch: known, pick: pick, romajiPick: romajiPick)
        }
        romajiLookups[lookupKey] = lookup
        var (result, complete) = await lookup.value
        if romajiLookups[lookupKey] == lookup { romajiLookups[lookupKey] = nil }
        result.linesFingerprint = fingerprint
        if complete, generation == romajiGeneration[cacheKey, default: 0], let data = try? JSONEncoder().encode(result) {
            try? data.write(to: romanizationFile(cacheKey), options: .atomic)
        }
        return result
    }

    /// The romaji, and whether every site answered (so it can be kept).
    private static func lookUpRomanized(title: String, artist: String, album: String?, duration: Double,
                                        lines: [String], musixmatch known: Musixmatch.Written?,
                                        pick: TranslationSource?, romajiPick: RomajiSource?)
        async -> (HumanRomaji, Bool) {
        var result = HumanRomaji()
        var complete = true
        var musixmatch = Musixmatch.Written()
        if let known {
            musixmatch = known
        } else { do {
            let found = try await Musixmatch.shared.fetch(title: title, artist: artist, album: album, duration: duration)
            musixmatch = found?.written ?? Musixmatch.Written()
        } catch {
            Diagnostics.shared.log("Lyrics: Musixmatch romaji failed for \(artist) – \(title): \(error.localizedDescription)",
                                   category: "lyrics")
            complete = false
        } }
        // UtaTime comes first for both romaji and translation (people's readings chosen per song);
        // Musixmatch fills in what it doesn't have, and this app's reading the rest.
        let musixmatchRomaji = romajiPick == .utaTime || romajiPick == .reading ? [:] : Self.romaji(musixmatch, for: lines)
        // By UtaTime.lineID, with the lines that go on into the next one within a Musixmatch line.
        let (musixmatchLines, musixmatchContinues) = Self.translation(musixmatch, for: lines)
        let sung = max(lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0 != "♪" }.count, 1)
        // Covering under half the song, Musixmatch's is a stray few lines, not a translation
        // (unless you picked it).
        let musixmatchUsable = pick == .musixmatch || Double(musixmatchLines.count) / Double(sung) >= 0.5

        let japanese = lines.filter(Romaji.containsJapanese).map(Musixmatch.key).filter { !$0.isEmpty }
        let wantsUtaTimeRomaji = romajiPick == nil || romajiPick == .utaTime
        let wantsUtaTimeTranslation = pick == nil || pick == .utaTime
        var utaTimeRomaji: [String: String] = [:]
        if !japanese.isEmpty, wantsUtaTimeRomaji || wantsUtaTimeTranslation {
            switch await UtaTime.romanized(title: title, artist: artist, lines: lines) {
            case let .found(utaTime):
                result.utaTime = .found
                if wantsUtaTimeRomaji { utaTimeRomaji = utaTime.romaji }
                if wantsUtaTimeTranslation, !utaTime.translation.isEmpty {
                    result.translation = utaTime.translation
                    result.continues = utaTime.continues  // The lines it joins into one block.
                    result.translationSource = "UtaTime"
                }
            case .notFound:
                result.utaTime = .notFound
            case .unreachable:
                result.utaTime = .unreachable
                complete = false
            }
        }
        // Romaji: UtaTime's, then Musixmatch's for lines it lacks.
        result.lines = utaTimeRomaji
        result.romajiFromUtaTime = !utaTimeRomaji.isEmpty
        for (key, text) in musixmatchRomaji where result.lines[key] == nil {
            result.lines[key] = text
            result.fromMusixmatch = true
        }
        // Translation: Musixmatch's when UtaTime has none (or you picked Musixmatch).
        if result.translation.isEmpty, pick != .utaTime, musixmatchUsable, !musixmatchLines.isEmpty {
            result.translation = musixmatchLines
            result.continues = musixmatchContinues
            result.translationSource = "Musixmatch"
        }
        return (result, complete)
    }

    /// Musixmatch's translation lined up with these lyrics as one continuous run of text, like
    /// UtaTime's, so it doesn't matter where either splits its lines (PetitLyrics' 繕って /
    /// 繕って 繕って against Musixmatch's one line) or how often a short line repeats. Lines it
    /// doesn't place (not Japanese, or not found) are matched by their own text.
    nonisolated static func translation(_ musixmatch: Musixmatch.Written, for lines: [String])
        -> (translation: [String: String], continues: Set<String>) {
        var translation: [String: String] = [:], continues = Set<String>()
        let ordered = musixmatch.translationInOrder
        if !ordered.isEmpty {
            let aligned = UtaTime.lineUp(japanese: ordered.map(\.original), translation: ordered.map(\.text), to: lines)
            translation = aligned.translation
            continues = aligned.continues
        }
        for (index, line) in lines.enumerated() {
            let id = UtaTime.lineID(index, line)
            // Not inside a run of lines that share one translated line.
            guard translation[id] == nil, !continues.contains(id),
                  index == 0 || !continues.contains(UtaTime.lineID(index - 1, lines[index - 1])),
                  let text = musixmatch.translation[Musixmatch.key(line)] else { continue }
            translation[id] = text
        }
        return (translation, continues)
    }

    /// Musixmatch's romaji by line (`Musixmatch.key`): word for word where its line is the same,
    /// else the part of its lines this line covers (lined up like the translation), when that's
    /// about as long as this app's own reading of the line (so a line it left out isn't half read).
    nonisolated static func romaji(_ musixmatch: Musixmatch.Written, for lines: [String]) -> [String: String] {
        var romaji = musixmatch.romaji
        // Musixmatch's romaji reads every 君 as the "-kun" after a name; on its own it's "kimi".
        var originals: [String: String] = [:]
        for pair in musixmatch.romajiInOrder { originals[Musixmatch.key(pair.original)] = pair.original }
        for line in lines { originals[Musixmatch.key(line)] = line }
        func fixed(_ text: String, _ key: String) -> String {
            originals[key].map { Romaji.kimi(in: text, for: $0) } ?? text
        }
        for (key, text) in romaji { romaji[key] = fixed(text, key) }
        let ordered = musixmatch.romajiInOrder
        guard !ordered.isEmpty else { return romaji }
        let aligned = UtaTime.lineUp(japanese: ordered.map(\.original), romaji: ordered.map(\.text), to: lines).romaji
        func letters(_ text: String) -> Int { text.filter(\.isLetter).count }
        for line in lines {
            let key = Musixmatch.key(line)
            guard romaji[key] == nil, let text = aligned[key] else { continue }
            let expected = Double(letters(Romaji.of(line) ?? ""))
            let found = Double(letters(text))
            if expected == 0 || (found >= expected * 0.6 && found <= expected * 1.6) { romaji[key] = Romaji.kimi(in: text, for: line) }
        }
        return romaji
    }

    private func remember(_ entry: Entry?, in file: URL) {
        if let data = try? JSONEncoder().encode(Stored(entry: entry, fetched: Date())) {
            try? data.write(to: file, options: .atomic)
        }
    }

    private func save(_ lrc: String, from source: LyricsSource, to file: URL?) {
        guard let file else { return }
        let text = "\(Self.fetchedMarker) \(source.rawValue)]\n" + lrc + "\n"
        try? Data(text.utf8).write(to: file, options: .atomic)
    }

    /// Which source a .lrc this app saved came from; nil for files you added yourself.
    nonisolated static func fetchedSource(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let head = String(decoding: (try? handle.read(upToCount: 128)) ?? Data(), as: UTF8.self)
        guard head.hasPrefix(fetchedMarker), let end = head.firstIndex(of: "]") else { return nil }
        return head[head.index(head.startIndex, offsetBy: fetchedMarker.count)..<end].trimmingCharacters(in: .whitespaces)
    }

    /// One LRCLIB result, for picking lyrics by hand.
    struct SearchResult: Identifiable, Hashable, Decodable {
        let id: Int
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?

        var isSynced: Bool { syncedLyrics?.isEmpty == false }
        var hasLyrics: Bool { isSynced || plainLyrics?.isEmpty == false }

        /// What gets saved as the song's .lrc: the synced lyrics if there are any.
        var fileText: String? {
            if let synced = syncedLyrics, !synced.isEmpty { return synced }
            if let plain = plainLyrics, !plain.isEmpty { return plain }
            return nil
        }

        var preview: Lyrics {
            if let synced = syncedLyrics, !synced.isEmpty {
                let lines = LyricsService.parseLRC(synced)
                if !lines.isEmpty { return .synced(lines) }
            }
            if let plain = plainLyrics, !plain.isEmpty { return .plain(plain.components(separatedBy: .newlines)) }
            return instrumental == true ? .instrumental : .notFound
        }
    }

    /// Free-text search on LRCLIB ("artist title", or anything else).
    func search(_ query: String) async throws -> [SearchResult] {
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        let (data, status) = try await get(components.url!)
        guard status == 200 else { throw URLError(.badServerResponse) }
        return (try? JSONDecoder().decode([SearchResult].self, from: data)) ?? []
    }

    /// Search Again: drops the remembered miss and any .lrc fetched earlier (files you added stay).
    func forget(cacheKey: String, fetchedFile: URL? = nil) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(MD5.hex(cacheKey) + ".json"))
        try? FileManager.default.removeItem(at: romanizationFile(cacheKey))
        romajiGeneration[cacheKey, default: 0] += 1
        romajiLookups = romajiLookups.filter { !$0.key.hasPrefix(cacheKey + "#") }
        musixmatchRomaji[cacheKey] = nil
        if let fetchedFile, Self.fetchedSource(of: fetchedFile) != nil {
            try? FileManager.default.removeItem(at: fetchedFile)
        }
    }

    private func fetch(title: String, artist: String, album: String?, duration: Double) async throws -> Entry? {
        if let album, duration > 0 {
            var components = URLComponents(string: "https://lrclib.net/api/get")!
            components.queryItems = [
                URLQueryItem(name: "track_name", value: title),
                URLQueryItem(name: "artist_name", value: artist),
                URLQueryItem(name: "album_name", value: album),
                URLQueryItem(name: "duration", value: String(Int(duration.rounded()))),
            ]
            let (data, status) = try await get(components.url!)
            if status == 200, let entry = try? JSONDecoder().decode(Entry.self, from: data) { return entry }
            if status != 404 && status != 400 { throw URLError(.badServerResponse) }
        }

        var components = URLComponents(string: "https://lrclib.net/api/search")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist),
        ]
        let (data, status) = try await get(components.url!)
        guard status == 200 else { throw URLError(.badServerResponse) }
        let results = (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
        let close = results.filter { entry in
            guard duration > 0, let other = entry.duration else { return true }
            return abs(other - duration) <= 5
        }
        return close.first(where: { $0.syncedLyrics?.isEmpty == false })
            ?? close.first(where: { $0.plainLyrics?.isEmpty == false || $0.instrumental == true })
    }

    private func get(_ url: URL) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func lyrics(from entry: Entry?) -> Lyrics {
        guard let entry else { return .notFound }
        if let synced = entry.syncedLyrics, !synced.isEmpty {
            let lines = parseLRC(synced)
            if !lines.isEmpty { return .synced(lines) }
        }
        if let plain = entry.plainLyrics, !plain.isEmpty {
            return .plain(plain.components(separatedBy: .newlines))
        }
        return entry.instrumental == true ? .instrumental : .notFound
    }

    private static let wordTag = try! NSRegularExpression(pattern: #"<(\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?)>"#)

    /// "[01:23.45] text" lines; a line may carry several timestamps. Enhanced LRC word timings
    /// ("[01:23.45] <01:23.45>some <01:23.90>words") become the line's `words`.
    static func parseLRC(_ text: String) -> [LyricLine] {
        let regex = try! NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2}(?:[.:]\d{1,3})?)\]"#)
        var lines: [(time: Double, text: String, words: [LyricWord], end: Double?)] = []
        for raw in text.components(separatedBy: .newlines) {
            let range = NSRange(raw.startIndex..., in: raw)
            let matches = regex.matches(in: raw, range: range)
            guard let last = matches.last, let textRange = Range(NSRange(location: last.range.upperBound,
                                                                         length: range.upperBound - last.range.upperBound), in: raw)
            else { continue }
            let rest = String(raw[textRange])
            let shown = wordTag.stringByReplacingMatches(in: rest, range: NSRange(rest.startIndex..., in: rest), withTemplate: "")
                .trimmingCharacters(in: .whitespaces)
            for match in matches {
                guard let minutes = Range(match.range(at: 1), in: raw).flatMap({ Double(raw[$0]) }),
                      let secondsText = Range(match.range(at: 2), in: raw).map({ raw[$0].replacingOccurrences(of: ":", with: ".") }),
                      let seconds = Double(secondsText) else { continue }
                let time = minutes * 60 + seconds
                // Word times are absolute, so they only fit a line that appears once.
                let (words, end): ([LyricWord], Double?) = matches.count == 1 ? wordTimings(in: rest, lineTime: time) : ([], nil)
                lines.append((time, shown.isEmpty ? "♪" : shown, words, end))
            }
        }
        let sorted = lines.sorted { $0.time < $1.time }
        // Empty lines (♪) only for real breaks, like Apple Music: a short gap between two sung
        // lines doesn't get one.
        let kept = sorted.indices.filter { index in
            guard sorted[index].text == "♪", sorted[index].words.isEmpty else { return true }
            let next = index + 1 < sorted.count ? sorted[index + 1].time : .infinity
            return next - sorted[index].time >= 6
        }
        return kept.enumerated().map { id, index in
            LyricLine(id: id, time: sorted[index].time, text: sorted[index].text,
                      words: sorted[index].words, wordsEnd: sorted[index].end)
        }
    }

    /// The words of an enhanced LRC line, each starting at its <mm:ss.xx> tag. A tag with nothing
    /// (or only spaces) after it marks where the word before it ends.
    private static func wordTimings(in rest: String, lineTime: Double) -> ([LyricWord], Double?) {
        let tags = wordTag.matches(in: rest, range: NSRange(rest.startIndex..., in: rest))
        guard !tags.isEmpty, let first = Range(tags[0].range, in: rest) else { return ([], nil) }
        var words: [LyricWord] = []
        var end: Double?
        let lead = String(rest[..<first.lowerBound])
        if !lead.trimmingCharacters(in: .whitespaces).isEmpty { words.append(LyricWord(time: lineTime, text: lead)) }
        for (index, tag) in tags.enumerated() {
            guard let tagRange = Range(tag.range, in: rest), let stampRange = Range(tag.range(at: 1), in: rest),
                  let time = seconds(String(rest[stampRange])) else { continue }
            let next = index + 1 < tags.count ? Range(tags[index + 1].range, in: rest)?.lowerBound ?? rest.endIndex : rest.endIndex
            let piece = String(rest[tagRange.upperBound..<next])
            if piece.trimmingCharacters(in: .whitespaces).isEmpty {
                if let last = words.indices.last {
                    words[last].end = time
                    words[last].text += piece
                }
                if index == tags.count - 1 { end = time }
            } else {
                words.append(LyricWord(time: time, text: piece))
            }
        }
        guard !words.isEmpty else { return ([], nil) }
        // Same spacing as the line text: no leading or trailing spaces on the line as a whole.
        words[0].text = String(words[0].text.drop(while: { $0 == " " }))
        while words[words.count - 1].text.hasSuffix(" ") { words[words.count - 1].text.removeLast() }
        return (words, end)
    }

    /// "mm:ss.xx" (or "mm:ss:xx") in seconds.
    private static func seconds(_ stamp: String) -> Double? {
        let parts = stamp.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let minutes = Double(parts[0]),
              let seconds = Double(parts[1].replacingOccurrences(of: ":", with: ".")) else { return nil }
        return minutes * 60 + seconds
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
