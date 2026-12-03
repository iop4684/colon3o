import Foundation

/// Romaji written by people, from UtaTime (utatime.com). The site has no API, so its pages are
/// read: a song has a Japanese page (/lyrics/<artist>/<song>/) and a romaji page at the same path
/// under /global/, both with the lyrics as a numbered list whose lines correspond one to one.
/// UtaTime has no timing; its romaji is matched to the synced lyrics by each line's text.
enum UtaTime {
    private static let base = "https://www.utatime.com"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    /// Romaji by line (`Musixmatch.key` of the Japanese line), or empty when the song isn't found.
    /// `lines` are the song's own lyrics, used to make sure a search result is this song.
    static func romanized(title: String, artist: String, lines: [String]) async -> [String: String] {
        let songKeys = Set(lines.map(Musixmatch.key).filter { !$0.isEmpty })
        guard !songKeys.isEmpty else { return [:] }
        var tried = Set<String>()
        // The artist's page first (cheap and exact when the address is guessed right), then search.
        var finders: [() async -> [String]] = [{ await fromArtistPage(title: title, artist: artist) }]
        for query in [title, "\(title) \(artist)"] { finders.append({ await search(query) }) }
        for find in finders {
            let paths = await find().filter { tried.insert($0).inserted }
            for path in paths.prefix(5) {
                guard let japanese = await lyricLines(at: base + path) else { continue }
                let keys = japanese.map(Musixmatch.key).filter { !$0.isEmpty }
                guard !keys.isEmpty else { continue }
                let overlap = Double(keys.filter(songKeys.contains).count) / Double(keys.count)
                guard overlap >= 0.4 else {
                    log("\(path) isn't this song (\(Int(overlap * 100))% of lines match)")
                    continue
                }
                guard let latin = await lyricLines(at: base + "/global" + path) else {
                    log("no romaji page for \(path)")
                    return [:]
                }
                guard latin.count == japanese.count else {
                    log("\(path): \(japanese.count) Japanese lines but \(latin.count) romaji lines")
                    return [:]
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
        return [:]
    }

    // MARK: Pages

    /// The site's search form (address, field name), read from its home page once.
    private static let searchForm = Task<(action: String, field: String)?, Never> {
        guard let html = await page(URL(string: base + "/")!) else { return nil }
        for form in matches(#"(<form[^>]*>.*?</form>)"#, in: html) {
            guard let input = matches(#"(<input[^>]*(?:type=["']?search|name=["']?(?:s|q|keyword|kw|word)["' >])[^>]*>)"#, in: form).first,
                  let field = matches(#"name=["']?([^"' >]+)"#, in: input).first else { continue }
            var action = matches(#"action=["']?([^"' >]+)"#, in: form).first ?? "/"
            action = action.replacingOccurrences(of: "&amp;", with: "&")
            if action.hasPrefix("/") { action = base + action }
            log("search form: \(action) ?\(field)=")
            return (action, field)
        }
        log("no search form on the home page")
        return nil
    }

    /// Song page paths for this title from the artist's page, whose address is guessed from the
    /// artist's name in romaji (ヨルシカ → /lyrics/yorushika/), in both name orders.
    private static func fromArtistPage(title: String, artist: String) async -> [String] {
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
            guard let html = await page(URL(string: base + "/lyrics/\(slug)/")!, quietly: true) else { continue }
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

    /// Song page paths (/lyrics/<artist>/<song>/) from the site's search, best first.
    private static func search(_ query: String) async -> [String] {
        guard let form = await searchForm.value, var components = URLComponents(string: form.action) else { return [] }
        components.queryItems = (components.queryItems ?? []) + [URLQueryItem(name: form.field, value: query)]
        guard let url = components.url, let html = await page(url) else { return [] }
        let pattern = #"(?:https?://www\.utatime\.com)?(?:/global)?(/lyrics/[^/"'?#\s]+/[^/"'?#\s]+/)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var seen = Set<String>()
        var paths: [String] = []
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 1), in: html) else { continue }
            let path = String(html[range])
            if path.hasSuffix("/english/") || path.hasPrefix("/lyrics/page/") { continue }
            if seen.insert(path).inserted { paths.append(path) }
        }
        if paths.isEmpty { log("search \"\(query)\": no results") }
        return paths
    }

    /// The lyrics on a song page, one string per line (blank lines kept), from its longest
    /// numbered list.
    private static func lyricLines(at address: String) async -> [String]? {
        guard let url = URL(string: address), let html = await page(url) else { return nil }
        let lists = matches(#"<ol[^>]*>(.*?)</ol>"#, in: html)
        let items = lists.map { matches(#"<li[^>]*>(.*?)</li>"#, in: $0) }.max { $0.count < $1.count } ?? []
        guard items.count >= 2 else {
            log("no lyrics list on \(address)")
            return nil
        }
        return items.map(plainText)
    }

    private static func page(_ url: URL, quietly: Bool = false) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("ja,en;q=0.8", forHTTPHeaderField: "Accept-Language")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                if !quietly || status != 404 { log("\(url.path) → HTTP \(status)") }
                return nil
            }
            return String(decoding: data, as: UTF8.self)
        } catch {
            log("\(url.path) failed: \(error.localizedDescription)")
            return nil
        }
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
