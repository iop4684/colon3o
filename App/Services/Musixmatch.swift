import Foundation

/// Musixmatch, the biggest lyrics catalogue: line-synced lyrics, often word-synced ("richsync"),
/// and for Japanese songs often a romanization and an English translation written by people.
/// (Only Japanese is asked for: other languages can be added later.)
///
/// It has no public API for this: like EeveeSpotify, colon3o talks to the endpoints Musixmatch's
/// own iOS app uses, with the anonymous token that app is handed. So it can stop working, or start
/// asking for a captcha, at any time; the other sources carry on regardless.
actor Musixmatch {
    static let shared = Musixmatch()

    struct Result {
        let lyrics: Lyrics
        /// The lyrics as .lrc text (word timings included when there are any), or nil for none.
        let lrc: String?
        /// Romaji and an English translation written by people, when Musixmatch has them.
        var written = Written()
    }

    /// A romanization or translation: each original line with its text.
    typealias Pairs = [(original: String, text: String)]

    /// Romaji and English translation written by people for a song.
    struct Written: Sendable {
        /// Romanized lines by their original text (see `key(_:)`).
        var romaji: [String: String] = [:]
        /// English translations by original line.
        var translation: [String: String] = [:]
        /// The same in the order of Musixmatch's own lyrics (else as Musixmatch lists them), so they
        /// can be lined up with other lyrics that split their lines elsewhere.
        var romajiInOrder: Pairs = []
        var translationInOrder: Pairs = []
    }

    enum Failure: LocalizedError {
        case noToken, captcha, server(Int)
        var errorDescription: String? {
            switch self {
            case .noToken: return "Musixmatch didn't hand out a token"
            case .captcha: return "Musixmatch is asking for a captcha"
            case let .server(code): return "Musixmatch answered \(code)"
            }
        }
    }

    private static let base = "https://apic-appmobile.musixmatch.com/ws/1.1/"
    /// Musixmatch's iOS app, then its desktop app, as it introduces itself.
    private static let appIDs = ["mac-ios-v2.0", "web-desktop-app-v1.0"]
    private var token: (value: String, appID: String)?

    // MARK: Lyrics

    /// nil when Musixmatch doesn't have the song; throws when it couldn't be asked.
    func fetch(title: String, artist: String, album: String?, duration: Double) async throws -> Result? {
        var query = ["q_track": title, "q_artist": artist, "subtitle_format": "mxm"]
        if let album, !album.isEmpty { query["q_album"] = album }
        if duration > 0 { query["q_duration"] = String(Int(duration.rounded())) }
        let message = try await call("macro.subtitles.get", query)
        guard let calls = (message["body"] as? [String: Any])?["macro_calls"] as? [String: Any],
              let match = Self.body(of: calls["matcher.track.get"])?["track"] as? [String: Any]
        else { return nil }

        // The matcher can be loose: make sure it's the same song.
        if let found = match["track_name"] as? String,
           !Self.titlesMatch(found, title) {
            Diagnostics.shared.log("Musixmatch: best match for \(artist) – \(title) was \(found); skipped", category: "lyrics")
            return nil
        }
        if (match["instrumental"] as? Int) == 1 { return Result(lyrics: .instrumental, lrc: nil) }
        let commonTrack = (match["commontrack_id"] as? Int).map(String.init)

        var lrc: String?
        var language: String?
        // Word-synced, when Musixmatch has it.
        if (match["has_richsync"] as? Int) == 1, let commonTrack,
           let richsync = try? await richsync(commonTrack: commonTrack, duration: duration) {
            lrc = richsync
        }
        // Line-synced.
        if let subtitle = ((Self.body(of: calls["track.subtitles.get"])?["subtitle_list"] as? [[String: Any]])?
            .first?["subtitle"] as? [String: Any]), (subtitle["restricted"] as? Int ?? 0) == 0 {
            language = subtitle["subtitle_language"] as? String
            if lrc == nil, let body = subtitle["subtitle_body"] as? String { lrc = Self.lrc(fromSubtitles: body) }
        }
        var lyrics: Lyrics?
        if let lrc {
            let lines = LyricsService.parseLRC(lrc)
            if !lines.isEmpty { lyrics = .synced(lines) }
        }
        // Plain text.
        if let entry = Self.body(of: calls["track.lyrics.get"])?["lyrics"] as? [String: Any],
           (entry["restricted"] as? Int ?? 0) == 0 {
            language = language ?? entry["lyrics_language"] as? String
            if lyrics == nil, let text = (entry["lyrics_body"] as? String).map(Self.withoutFooter), !text.isEmpty {
                lyrics = .plain(text.components(separatedBy: "\n"))
                lrc = text
            }
        }
        guard let lyrics else { return nil }

        var romanized: Pairs = [], translated: Pairs = []
        let lines: [String] = switch lyrics {
        case let .synced(synced): synced.map(\.text)
        case let .plain(plain): plain
        default: []
        }
        if let language, language == "ja", let commonTrack {
            async let romaji = try? romanization(commonTrack: commonTrack, language: language)
            async let english = try? translations(commonTrack: commonTrack, into: "en")
            romanized = await romaji ?? []
            translated = await english ?? []
            // The matched entry's romaji or translation can be left half done (TOA's
            // ツギハギスタッカート: 2 junk lines of English) while another entry of the same song by
            // the same artist has it whole (51 lines): look there when it covers under half.
            let distinct = Set(lines.map(Self.key).filter { !$0.isEmpty }).count
            let thin = { (found: Pairs) in Double(Self.byLine(found).count) < Double(distinct) * 0.5 }
            if distinct > 0, thin(translated) || thin(romanized) {
                let better = await otherEntries(title: title, artist: artist, duration: duration, excluding: commonTrack,
                                                needsTranslation: thin(translated), needsRomaji: thin(romanized),
                                                language: language)
                if Self.byLine(better.translated).count > Self.byLine(translated).count { translated = better.translated }
                if Self.byLine(better.romanized).count > Self.byLine(romanized).count { romanized = better.romanized }
            }
        }
        let written = Written(romaji: Self.byLine(romanized), translation: Self.byLine(translated),
                              romajiInOrder: Self.inOrder(romanized, of: lines),
                              translationInOrder: Self.inOrder(translated, of: lines))
        return Result(lyrics: lyrics, lrc: lrc, written: written)
    }

    /// The fullest romaji and translation among a few other entries of the same song by the same
    /// artist (other releases, "feat." versions), found with Musixmatch's search.
    private func otherEntries(title: String, artist: String, duration: Double, excluding commonTrack: String,
                              needsTranslation: Bool, needsRomaji: Bool, language: String)
        async -> (translated: Pairs, romanized: Pairs) {
        guard let message = try? await call("track.search", ["q_track": title, "q_artist": artist,
                                                              "page_size": "8", "s_track_rating": "desc"]),
              let list = (message["body"] as? [String: Any])?["track_list"] as? [[String: Any]]
        else { return ([], []) }
        let candidates = list.compactMap { $0["track"] as? [String: Any] }.filter { track in
            guard let id = (track["commontrack_id"] as? Int).map(String.init), id != commonTrack,
                  (track["has_lyrics"] as? Int) == 1,
                  let name = track["track_name"] as? String, Self.titlesMatch(name, title) else { return false }
            // Same length, give or take: a different song or a long remix is left out.
            if duration > 0, let length = track["track_length"] as? Int, length > 0, abs(Double(length) - duration) > 15 {
                return false
            }
            return true
        }.prefix(3)
        var best: (translated: Pairs, romanized: Pairs) = ([], [])
        for track in candidates {
            guard let id = (track["commontrack_id"] as? Int).map(String.init) else { continue }
            if needsTranslation, let found = try? await translations(commonTrack: id, into: "en"), Self.byLine(found).count > Self.byLine(best.translated).count {
                best.translated = found
            }
            if needsRomaji, let found = try? await romanization(commonTrack: id, language: language), Self.byLine(found).count > Self.byLine(best.romanized).count {
                best.romanized = found
            }
        }
        if !best.translated.isEmpty || !best.romanized.isEmpty {
            Diagnostics.shared.log("Musixmatch: \(artist) – \(title): used another entry's "
                                   + "translation (\(best.translated.count)) / romaji (\(best.romanized.count))", category: "lyrics")
        }
        return best
    }

    /// `[{"ts": 12.3, "te": 15.1, "l": [{"c": "word", "o": 0.0}, {"c": " ", "o": 0.4}, …], "x": "line"}, …]`
    /// as enhanced LRC: `[00:12.30]<00:12.30>word <00:12.70>next<00:15.10>`.
    private func richsync(commonTrack: String, duration: Double) async throws -> String? {
        var query = ["commontrack_id": commonTrack]
        if duration > 0 { query["f_richsync_length"] = String(Int(duration.rounded())) }
        let message = try await call("track.richsync.get", query)
        guard let body = ((message["body"] as? [String: Any])?["richsync"] as? [String: Any])?["richsync_body"] as? String,
              let lines = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [[String: Any]]
        else { return nil }
        var out: [String] = []
        for line in lines {
            guard let start = line["ts"] as? Double else { continue }
            let end = line["te"] as? Double
            let pieces = line["l"] as? [[String: Any]] ?? []
            var text = "[\(PetitLyrics.stamp(Int(start * 1000)))]"
            for piece in pieces {
                let characters = piece["c"] as? String ?? ""
                guard !characters.trimmingCharacters(in: .whitespaces).isEmpty else {
                    text += characters  // spaces belong to the word before
                    continue
                }
                let offset = piece["o"] as? Double ?? 0
                text += "<\(PetitLyrics.stamp(Int((start + offset) * 1000)))>\(characters)"
            }
            if pieces.isEmpty { text += line["x"] as? String ?? "" }
            if let end, !pieces.isEmpty { text += "<\(PetitLyrics.stamp(Int(end * 1000)))>" }
            out.append(text)
        }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    /// `[{"text": "line", "time": {"total": 12.34}}, …]` as LRC.
    private static func lrc(fromSubtitles body: String) -> String? {
        guard let lines = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [[String: Any]] else { return nil }
        let out = lines.compactMap { line -> String? in
            guard let total = (line["time"] as? [String: Any])?["total"] as? Double else { return nil }
            return "[\(PetitLyrics.stamp(Int(total * 1000)))]\(line["text"] as? String ?? "")"
        }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    /// Musixmatch's romanization ("rj" for Japanese), by original line.
    private func romanization(commonTrack: String, language: String) async throws -> Pairs {
        try await translations(commonTrack: commonTrack, into: "r" + language.prefix(1))
    }

    /// A translation (or romanization) written by people: each original line with its text, as
    /// Musixmatch lists them.
    private func translations(commonTrack: String, into language: String) async throws -> Pairs {
        let message = try await call("crowd.track.translations.get",
                                     ["commontrack_id": commonTrack, "selected_language": language])
        let list = (message["body"] as? [String: Any])?["translations_list"] as? [[String: Any]] ?? []
        var result: Pairs = []
        for item in list {
            guard let translation = item["translation"] as? [String: Any],
                  let original = (translation["subtitle_matched_line"] as? String) ?? (translation["matched_line"] as? String),
                  let romanized = translation["description"] as? String,
                  !romanized.trimmingCharacters(in: .whitespaces).isEmpty
            else { continue }
            var text = romanized.trimmingCharacters(in: .whitespacesAndNewlines)
            // Some romanizers write a trailing "･･･" or "…" as a stray "u" ("itai kana u").
            if language.hasPrefix("r"), text.hasSuffix(" u"),
               original.trimmingCharacters(in: .whitespaces).last.map({ "･・…．.".contains($0) }) == true {
                text = String(text.dropLast(2))
            }
            result.append((original: original, text: text))
        }
        return result
    }

    /// Some entries write readings in brackets after the kanji (気（き）づかない).
    private static func withoutReadings(_ line: String) -> String {
        line.replacingOccurrences(of: #"[（(][\p{Hiragana}\p{Katakana}ー]+[）)]"#, with: "", options: .regularExpression)
    }

    /// By original line (`key(_:)`); lines with readings in brackets are matched without them too,
    /// so they still meet the lyrics' plain lines.
    private static func byLine(_ pairs: Pairs) -> [String: String] {
        var result: [String: String] = [:]
        for (original, text) in pairs {
            result[key(original)] = text
            let plain = withoutReadings(original)
            if plain != original, result[key(plain)] == nil { result[key(plain)] = text }
        }
        return result
    }

    /// In the order of Musixmatch's own lyrics (each sung line with its text, a repeat each time)
    /// when they're the lines it was written for; otherwise as Musixmatch lists them.
    private static func inOrder(_ pairs: Pairs, of lines: [String]) -> Pairs {
        guard !pairs.isEmpty else { return [] }
        let found = byLine(pairs)
        let ordered: Pairs = lines.filter { !key($0).isEmpty }.map { (original: withoutReadings($0), text: found[key($0)] ?? "") }
        let covered = Set(lines.map(key).filter { found[$0] != nil }).count
        let written = Set(pairs.map { key($0.original) }).count
        guard covered > 0, Double(covered) >= Double(written) * 0.8 else {
            return pairs.map { (original: withoutReadings($0.original), text: $0.text) }
        }
        return ordered
    }

    /// How a line is looked up in a romanization: letters and digits only (kana and kanji
    /// included), so spacing and punctuation differences between sources don't matter.
    nonisolated static func key(_ line: String) -> String {
        String(line.precomposedStringWithCompatibilityMapping.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    // MARK: Requests

    private func call(_ method: String, _ parameters: [String: String], retried: Bool = false) async throws -> [String: Any] {
        let token = try await currentToken()
        var components = URLComponents(string: Self.base + method)!
        components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
            + [URLQueryItem(name: "app_id", value: token.appID), URLQueryItem(name: "usertoken", value: token.value),
               URLQueryItem(name: "format", value: "json")]
        guard let url = components.url else { throw Failure.server(0) }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? [String: Any]
        else { throw Failure.server(status) }
        let header = message["header"] as? [String: Any]
        let code = header?["status_code"] as? Int ?? 200
        if code == 401 {
            forgetToken()
            if (header?["hint"] as? String) == "captcha" { throw Failure.captcha }
            if !retried { return try await call(method, parameters, retried: true) }
            throw Failure.noToken
        }
        if code == 404 { return [:] }
        guard code == 200 else { throw Failure.server(code) }
        return message
    }

    private func currentToken() async throws -> (value: String, appID: String) {
        if let token { return token }
        let defaults = UserDefaults.standard
        if let value = defaults.string(forKey: "musixmatch.token"), let appID = defaults.string(forKey: "musixmatch.appID") {
            token = (value, appID)
            return (value, appID)
        }
        for appID in Self.appIDs {
            guard let url = URL(string: Self.base + "token.get?app_id=\(appID)&format=json"),
                  let answer = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15)),
                  let body = (((try? JSONSerialization.jsonObject(with: answer.0)) as? [String: Any])?["message"] as? [String: Any])?["body"] as? [String: Any],
                  let value = body["user_token"] as? String, !value.isEmpty, value != "UpgradeRequired"
            else { continue }
            defaults.set(value, forKey: "musixmatch.token")
            defaults.set(appID, forKey: "musixmatch.appID")
            token = (value, appID)
            return (value, appID)
        }
        throw Failure.noToken
    }

    private func forgetToken() {
        token = nil
        UserDefaults.standard.removeObject(forKey: "musixmatch.token")
        UserDefaults.standard.removeObject(forKey: "musixmatch.appID")
    }

    // MARK: Helpers

    /// A macro call's body, when that call succeeded.
    private static func body(of call: Any?) -> [String: Any]? {
        guard let message = (call as? [String: Any])?["message"] as? [String: Any],
              (message["header"] as? [String: Any])?["status_code"] as? Int == 200 else { return nil }
        return message["body"] as? [String: Any]
    }

    /// Plain lyrics end with "******* This Lyrics is NOT for Commercial use *******" and an id.
    private static func withoutFooter(_ text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        if let footer = lines.firstIndex(where: { $0.hasPrefix("*******") }) { lines = Array(lines[..<footer]) }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func titlesMatch(_ a: String, _ b: String) -> Bool {
        let x = TrackMatcher.normalizeTitle(a), y = TrackMatcher.normalizeTitle(b)
        guard !x.isEmpty, !y.isEmpty else { return true }
        return x == y || x.contains(y) || y.contains(x)
    }
}
