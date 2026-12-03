import Foundation

/// Romaji written by people, from UtaTime (utatime.com). The site has no API, so its pages are
/// read: a song has a Japanese page (/lyrics/<artist>/<song>/) and a romaji page at the same path
/// under /global/, both with the lyrics as a numbered list whose lines correspond one to one.
/// UtaTime has no timing; its romaji is matched to the synced lyrics by each line's text.
enum UtaTime {
    private static let base = "https://www.utatime.com"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    enum Outcome {
        /// Romaji by line (`Musixmatch.key` of the Japanese line).
        case found([String: String])
        case notFound
        /// Offline, timed out or blocked.
        case unreachable
    }

    private struct Unreachable: Error {}

    /// `lines` are the song's own lyrics, used to make sure a page found is this song.
    static func romanized(title: String, artist: String, lines: [String]) async -> Outcome {
        do {
            return try await find(title: title, artist: artist, lines: lines).map(Outcome.found) ?? .notFound
        } catch {
            return .unreachable
        }
    }

    private static func find(title: String, artist: String, lines: [String]) async throws -> [String: String]? {
        let songKeys = Set(lines.map(Musixmatch.key).filter { !$0.isEmpty })
        guard !songKeys.isEmpty else { return nil }
        var tried = Set<String>()
        // The song is found on the artist's page. (The site's search is run by script, not a page.)
        let finders: [() async throws -> [String]] = [{ try await fromArtistPage(title: title, artist: artist) }]
        for find in finders {
            let paths = try await find().filter { tried.insert($0).inserted }
            for path in paths.prefix(5) {
                guard let japanese = try await lyricLines(at: base + path, romaji: false) else { continue }
                let keys = japanese.map(Musixmatch.key).filter { !$0.isEmpty }
                guard !keys.isEmpty else { continue }
                let overlap = Double(keys.filter(songKeys.contains).count) / Double(keys.count)
                guard overlap >= 0.4 else {
                    log("\(path) isn't this song (\(Int(overlap * 100))% of lines match)")
                    continue
                }
                guard let latin = try await lyricLines(at: base + "/global" + path, romaji: true) else {
                    log("no romaji page for \(path)")
                    return nil
                }
                guard latin.count == japanese.count else {
                    log("\(path): \(japanese.count) Japanese lines but \(latin.count) romaji lines")
                    return nil
                }
                var result: [String: String] = [:]
                for (index, (ja, ro)) in zip(japanese, latin).enumerated() {
                    let key = Musixmatch.key(ja)
                    let romaji = ro.trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty, !romaji.isEmpty, Romaji.containsJapanese(ja) else { continue }
                    if result[key] == nil { result[key] = romaji }
                    // A synced line that's two of UtaTime's lines run together.
                    if index + 1 < japanese.count {
                        let nextRomaji = latin[index + 1].trimmingCharacters(in: .whitespaces)
                        let joined = Musixmatch.key(ja + japanese[index + 1])
                        if !nextRomaji.isEmpty, result[joined] == nil { result[joined] = romaji + " " + nextRomaji }
                    }
                }
                log("found \(path): \(japanese.count) lines, \(Int(overlap * 100))% match")
                return result
            }
        }
        log("not found: \(artist) – \(title)")
        return nil
    }

    // MARK: Pages

    /// Song page paths for this title from the artist's page, whose address is guessed from the
    /// artist's name in romaji (ヨルシカ → /lyrics/yorushika/), in both name orders.
    private static func fromArtistPage(title: String, artist: String) async throws -> [String] {
        var names: [String] = []
        if artist.allSatisfy(\.isASCII) { names.append(artist) }
        if let romaji = Romaji.of(artist) { names.append(romaji) }
        var slugs: [String] = []
        for name in names {
            let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
            guard !words.isEmpty else { continue }
            for candidate in [words.joined(separator: "-"), words.joined(), words.reversed().joined(separator: "-")]
            where !slugs.contains(candidate) { slugs.append(candidate) }
        }
        let wanted = Musixmatch.key(title)
        guard !wanted.isEmpty else { return [] }
        for slug in slugs {
            guard let html = try await page(URL(string: base + "/lyrics/\(slug)/")!) else { continue }
            // Each song is a link to /lyrics/<slug>/<song>/ whose text includes its title.
            let pattern = #"<a[^>]+href=["'](?:https?://www\.utatime\.com)?(/lyrics/"# + NSRegularExpression.escapedPattern(for: slug)
                + #"/[^/"']+/)["'][^>]*>(.*?)</a>"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { continue }
            var exact: [String] = [], partial: [String] = []
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let pathRange = Range(match.range(at: 1), in: html), let textRange = Range(match.range(at: 2), in: html) else { continue }
                let path = String(html[pathRange]), text = Musixmatch.key(plainText(String(html[textRange])))
                if path.hasSuffix("/english/") || text.isEmpty { continue }
                if text == wanted { exact.append(path) } else if text.contains(wanted) { partial.append(path) }
            }
            let found = Array(NSOrderedSet(array: exact + partial)) as? [String] ?? []
            log("artist page /lyrics/\(slug)/: \(found.isEmpty ? "no song titled \(title)" : found.joined(separator: ", "))")
            if !found.isEmpty { return found }
        }
        return []
    }

    /// The lyrics on a song page, one string per line. The page carries the whole lyrics as one
    /// run of text in its structured data (lines joined by spaces); the lines are the longest run
    /// of the page's visible lines that follow that text in order, so the page's layout doesn't
    /// matter.
    private static func lyricLines(at address: String, romaji: Bool) async throws -> [String]? {
        guard let url = URL(string: address), let html = try await page(url) else { return nil }
        // The romaji page also carries the Japanese; only the text in the wanted script counts.
        let texts = structuredLyrics(in: html).filter { Romaji.containsJapanese($0) != romaji }
            .map(Musixmatch.key).filter { $0.count >= 10 }
        guard !texts.isEmpty else {
            log("no lyrics data on \(url.path)")
            return nil
        }
        // Visible text, one line per line break or block.
        var visible = html.replacingOccurrences(of: #"<(script|style|noscript)[^>]*>.*?</\1>"#, with: "",
                                                options: [.regularExpression, .caseInsensitive])
        visible = visible.replacingOccurrences(of: #"<br\s*/?>|</?(p|div|li|ol|ul|h[1-6]|span|section|article|tr|td)\b[^>]*>"#,
                                               with: "\n", options: [.regularExpression, .caseInsensitive])
        let lines = visible.components(separatedBy: "\n").map { line -> String in
            var text = plainText(line)
            // Line numbers, when they're part of the text ("12.").
            if let range = text.range(of: #"^\d{1,3}\.\s*"#, options: .regularExpression) { text.removeSubrange(range) }
            return text
        }.filter { !$0.isEmpty }
        var best: [String] = []
        for text in texts {
            var run: [String] = []
            var cursor = text.startIndex
            func close() {
                if run.count > best.count { best = run }
                run = []
                cursor = text.startIndex
            }
            for line in lines {
                let key = Musixmatch.key(line)
                guard !key.isEmpty else { continue }
                // In order, and not far ahead: the next line of the lyrics follows the last one.
                if let found = text.range(of: key, range: cursor..<text.endIndex),
                   run.isEmpty || text.distance(from: cursor, to: found.lowerBound) <= 2 {
                    run.append(line)
                    cursor = found.upperBound
                } else if let found = text.range(of: key) {
                    close()
                    run.append(line)
                    cursor = found.upperBound
                } else {
                    close()
                }
            }
            close()
        }
        guard best.count >= 2 else {
            log("couldn't find the lyrics lines on \(url.path) (\(lines.count) lines of text)")
            return nil
        }
        return best
    }

    /// The lyrics texts in the page's structured data (JSON-LD): every "text" under a "lyrics" or
    /// "workExample" entry.
    private static func structuredLyrics(in html: String) -> [String] {
        var found: [String] = []
        func collect(_ value: Any, inLyrics: Bool) {
            if let dictionary = value as? [String: Any] {
                for (key, item) in dictionary {
                    if inLyrics, key == "text", let text = item as? String { found.append(text) }
                    collect(item, inLyrics: inLyrics || key == "lyrics" || key == "workExample")
                }
            } else if let array = value as? [Any] {
                for item in array { collect(item, inLyrics: inLyrics) }
            }
        }
        for script in matches(#"<script[^>]*application/ld\+json[^>]*>(.*?)</script>"#, in: html) {
            if let data = script.data(using: .utf8), let json = try? JSONSerialization.jsonObject(with: data) {
                collect(json, inLyrics: false)
            }
        }
        return found
    }

    /// The page, or nil when there's no such page (404). Throws when the site can't be reached.
    private static func page(_ url: URL) async throws -> String? {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("ja,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        let data: Data, response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            log("\(url.path) failed: \(error.localizedDescription)")
            throw Unreachable()
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 404 { return nil }
        guard status == 200 else {
            log("\(url.path) → HTTP \(status)")
            throw Unreachable()
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: HTML

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        }
    }

    private static func plainText(_ html: String) -> String {
        var text = html.replacingOccurrences(of: #"<br\s*/?>"#, with: " ", options: [.regularExpression, .caseInsensitive])
        text = text.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        let named = ["&amp;": "&", "&quot;": "\"", "&#039;": "'", "&apos;": "'", "&lt;": "<", "&gt;": ">", "&nbsp;": " "]
        for (entity, character) in named { text = text.replacingOccurrences(of: entity, with: character) }
        if let regex = try? NSRegularExpression(pattern: #"&#(x?)([0-9a-fA-F]+);"#) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let whole = Range(match.range, in: text), let hexRange = Range(match.range(at: 1), in: text),
                      let numberRange = Range(match.range(at: 2), in: text),
                      let value = UInt32(text[numberRange], radix: text[hexRange].isEmpty ? 10 : 16),
                      let scalar = Unicode.Scalar(value) else { continue }
                text.replaceSubrange(whole, with: String(Character(scalar)))
            }
        }
        return text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func log(_ message: String) {
        Diagnostics.shared.log("Lyrics: UtaTime " + message, category: "lyrics")
    }
}
