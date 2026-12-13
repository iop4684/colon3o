import Foundation

/// Romaji (and English translations) written by people, from UtaTime (utatime.com). The site
/// has no API, so its pages are read. A song's /global/ page has three blocks with the same
/// numbered lines: #Romaji, #Original (the Japanese) and, for some songs, #English. UtaTime has no
/// timing; the synced lyrics are matched to its Japanese as one continuous text.
enum UtaTime {
    private static let base = "https://www.utatime.com"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    struct Found {
        /// By `Musixmatch.key` of the synced line.
        var romaji: [String: String] = [:]
        /// By `UtaTime.lineID` (line number and text), since a repeated line can have a
        /// different translation each time.
        var translation: [String: String] = [:]
        /// Synced lines (`lineID`) that go on into the next one within the same UtaTime line;
        /// they're shown merged into one, with the translation under it.
        var continues: Set<String> = []
    }

    /// A synced line by its number and text, so a stale entry (the lyrics changed) never matches.
    static func lineID(_ index: Int, _ text: String) -> String { "\(index)|\(Musixmatch.key(text))" }

    enum Outcome {
        case found(Found)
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

    private static func find(title: String, artist: String, lines: [String]) async throws -> Found? {
        guard lines.contains(where: Romaji.containsJapanese) else { return nil }
        // The song is found on the artist's page. (The site's search is run by script, not a page.)
        for path in try await fromArtistPage(title: title, artist: artist).prefix(5) {
            guard let url = URL(string: base + "/global" + path), let html = try await page(url) else {
                log("no romaji page for \(path)")
                continue
            }
            let blocks = panels(in: html)
            log("/global\(path) blocks: " + blocks.map { "\($0.id) (\($0.lines.count))" }.joined(separator: ", "))
            guard let japanese = blocks.first(where: { $0.id == "Original" })?.lines,
                  let romaji = blocks.first(where: { $0.id == "Romaji" })?.lines else {
                log("couldn't read the lyrics on /global\(path)")
                continue
            }
            // Is this the song? Most of its Japanese lines should be somewhere in UtaTime's.
            let check = align(japanese: japanese, romaji: nil, translation: nil, to: lines)
            let share = check.total == 0 ? 0 : Double(check.matched) / Double(check.total)
            guard share >= 0.6 else {
                log("\(path) isn't this song (\(Int(share * 100))% of lines match)")
                continue
            }
            guard romaji.count == japanese.count else {
                log("\(path): \(japanese.count) Japanese lines but \(romaji.count) romaji lines")
                return nil
            }
            // The English translation: a block labelled English (an official one first), else
            // any other block in Latin script.
            let others = blocks.filter { $0.id != "Original" && $0.id != "Romaji" && !$0.id.localizedCaseInsensitiveContains("romaji") }
            let candidates = others.filter { $0.id.localizedCaseInsensitiveContains("english") }
                .sorted { $0.id.localizedCaseInsensitiveContains("official") && !$1.id.localizedCaseInsensitiveContains("official") }
                + others.filter { !$0.id.localizedCaseInsensitiveContains("english") && !$0.lines.contains(where: Romaji.containsJapanese) }
            var english: [String]?
            for candidate in candidates {
                if let lines = linedUp(candidate.lines, with: japanese) { english = lines; break }
                log("\(path): translation \(candidate.id) has \(candidate.lines.count) lines, Japanese \(japanese.count)")
            }
            let result = align(japanese: japanese, romaji: romaji, translation: english, to: lines)
            log("found \(path): romaji for \(result.matched) of \(result.total) Japanese lines"
                + (english == nil ? ", no translation" : ", with translation"))
            return Found(romaji: result.romaji, translation: result.translation, continues: result.continues)
        }
        log("not found: \(artist) – \(title)")
        return nil
    }

    /// Another site's translation, given as its Japanese lines with the translated line of each,
    /// lined up with the song's lines the same way as UtaTime's own (so it doesn't matter where
    /// either splits its lines).
    static func lineUp(japanese: [String], translation: [String], to song: [String])
        -> (translation: [String: String], continues: Set<String>, matched: Int, total: Int) {
        let result = align(japanese: japanese, romaji: nil, translation: translation, to: song)
        return (result.translation, result.continues, result.matched, result.total)
    }

    /// Another site's romaji (Japanese lines with the romaji of each), lined up with the song's
    /// lines like UtaTime's own, by original line (`Musixmatch.key`).
    static func lineUp(japanese: [String], romaji: [String], to song: [String])
        -> (romaji: [String: String], matched: Int, total: Int) {
        let result = align(japanese: japanese, romaji: romaji, translation: nil, to: song)
        return (result.romaji, result.matched, result.total)
    }

    // MARK: Matching

    /// A line cut down to its letters and digits (the same as `Musixmatch.key`), with where each
    /// kept character sits in the line (UTF-16), to map a match back onto the words.
    private struct Keyed {
        var characters: [Character] = []
        var offsets: [Int] = []
    }

    private static func keyed(_ line: String) -> Keyed {
        var result = Keyed()
        var offset = 0
        for character in line {
            let normalized = String(character).precomposedStringWithCompatibilityMapping.lowercased()
            for scalar in normalized.unicodeScalars where CharacterSet.alphanumerics.contains(scalar) {
                result.characters.append(Character(scalar))
                result.offsets.append(offset)
            }
            offset += String(character).utf16.count
        }
        return result
    }

    /// Readings written after a word in brackets (色彩(いろ)), which the synced lyrics don't have.
    private static func withoutReadings(_ line: String) -> String {
        line.replacingOccurrences(of: #"[（(][ぁ-ゖァ-ヺー・]+[）)]"#, with: "", options: .regularExpression)
    }

    /// Matches the song's lines to UtaTime's as one continuous run of text, so it doesn't matter
    /// where either splits its lines: each synced line is found in UtaTime's Japanese (in order,
    /// allowing repeats) and gets the romaji of the part it covers: whole lines, or the matching
    /// words of a line it shares with the next synced line. A line written a little differently
    /// (another kanji, a kana more or less, an "あぁ" UtaTime leaves out) still matches: the
    /// closest place is used, and characters at either end that UtaTime doesn't have are read by
    /// this app. A phrase the line sings twice at its end (見たいだけ 見たいだけ) still matches where
    /// UtaTime writes it once. Each of UtaTime's translated lines goes to the synced line where it ends.
    private static func align(japanese: [String], romaji: [String]?, translation: [String]?,
                              to song: [String]) -> (romaji: [String: String], translation: [String: String], continues: Set<String>,
                                                     matched: Int, total: Int) {
        let texts = japanese.map(withoutReadings)
        let keys = texts.map(keyed)
        var stream: [Character] = []
        var owner: [Int] = []     // Which UtaTime line each character of the stream is from.
        var place: [Int] = []     // Its place among that line's characters.
        for (index, key) in keys.enumerated() {
            stream += key.characters
            owner += Array(repeating: index, count: key.characters.count)
            place += Array(0..<key.characters.count)
        }
        let words = romaji?.map { $0.split(whereSeparator: \.isWhitespace).map(String.init) } ?? []
        func letters(_ text: String) -> Int { text.filter(\.isLetter).count }

        /// Which word of UtaTime line `line` starts at its character `position`: where the romaji
        /// before it is about as long as this app's reading of the Japanese before it.
        func wordIndex(_ line: Int, at position: Int) -> Int {
            let count = words[line].count, length = keys[line].characters.count
            if position <= 0 { return 0 }
            if position >= length { return count }
            let before = String(decoding: Array(texts[line].utf16)[..<keys[line].offsets[position]], as: UTF16.self)
            let target = letters(Romaji.of(before) ?? "")
            guard target > 0 else { return Int((Double(position) / Double(length) * Double(count)).rounded()) }
            var best = 0, bestGap = Int.max, sum = 0
            for index in 0...count {
                let gap = abs(sum - target)
                if gap < bestGap { best = index; bestGap = gap }
                if index < count { sum += letters(words[line][index]) }
            }
            return best
        }

        var romajiResult: [String: String] = [:], translationResult: [String: String] = [:]
        var continues = Set<String>()
        var matched = 0, total = 0
        var cursor = 0
        // Where each song line sits in UtaTime's text, in song order.
        // A phrase sung again at the end of a line (見たいだけ 見たいだけ) is often written once on
        // UtaTime: the line is found without it, and its romaji repeated after it unless UtaTime
        // has it too.
        var placed: [(line: Int, hit: Hit, clean: String, needle: Keyed, echo: Echo?)] = []
        for (lineIndex, line) in song.enumerated() where Romaji.containsJapanese(line) {
            let (clean, echo) = withoutEcho(withoutReadings(line))
            let needle = keyed(clean)
            guard !needle.characters.isEmpty else { continue }
            total += 1
            guard var hit = locate(needle.characters, in: stream, from: cursor) else { continue }
            var repeated = echo
            if var found = repeated {
                // UtaTime writes the repeat as well: it's part of this line.
                let last = owner[hit.end - 1]
                while found.times > 0, hit.end + found.characters.count <= stream.count,
                      stream[hit.end..<hit.end + found.characters.count].elementsEqual(found.characters),
                      owner[hit.end + found.characters.count - 1] == last {
                    hit.end += found.characters.count
                    found.times -= 1
                }
                repeated = found.times > 0 ? found : nil
            }
            cursor = hit.end
            matched += 1
            placed.append((lineIndex, hit, clean, needle, repeated))
        }
        for (order, entry) in placed.enumerated() {
            let (lineIndex, hit, clean, needle, echo) = entry
            let start = hit.start, end = hit.end  // End exclusive.
            let first = owner[start], last = owner[end - 1]
            let line = song[lineIndex]
            let id = lineID(lineIndex, line)
            // Ends partway through an UtaTime line, and the next line placed picks up from there
            // (the rest of that UtaTime line is sung in it). Ending partway through alone isn't
            // enough: UtaTime can have a word or two this line doesn't, or the next line can be
            // a pause or one that didn't match.
            let endsInside = place[end - 1] + 1 < keys[last].characters.count
            let next = order + 1 < placed.count ? placed[order + 1] : nil
            let nextPicksUp = endsInside && next.map { owner[$0.hit.start] == last && $0.hit.start > start } ?? false
            // Shown merged with the next line only when that's the very next line of the song
            // (never across a blank pause or ♪).
            if nextPicksUp, next?.line == lineIndex + 1 { continues.insert(id) }
            // Each UtaTime line's translation goes under the song line where that line ends: the
            // last one this line reaches, unless the next line carries on with it.
            if let translation {
                let ending = (first...last).filter { $0 != last || !nextPicksUp }
                let text = ending.map { translation[$0].trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                if !text.isEmpty { translationResult[id] = text.joined(separator: " ") }
            }
            let key = Musixmatch.key(line)
            guard romaji != nil, romajiResult[key] == nil else { continue }
            var parts: [String] = []
            // The characters at either end that UtaTime doesn't have, read by this app.
            let utf16 = Array(clean.utf16)
            if hit.head > 0, let read = Romaji.of(String(decoding: utf16[..<needle.offsets[hit.head]], as: UTF16.self)) {
                parts.append(read)
            }
            for index in first...last {
                let from = index == first ? place[start] : 0
                let to = index == last ? place[end - 1] + 1 : keys[index].characters.count
                let firstWord = wordIndex(index, at: from), lastWord = wordIndex(index, at: to)
                if firstWord < lastWord { parts += words[index][firstWord..<lastWord] }
            }
            if hit.tail > 0 {
                let from = needle.offsets[needle.characters.count - hit.tail]
                if let read = Romaji.of(String(decoding: utf16[from...], as: UTF16.self)) { parts.append(read) }
            }
            // The repeat UtaTime doesn't write: the last words, as many as read about as long as it.
            if let echo, !parts.isEmpty {
                let target = letters(Romaji.of(echo.text) ?? echo.text)
                var count = 1, sum = letters(parts[parts.count - 1])
                while count < parts.count, abs(sum + letters(parts[parts.count - 1 - count]) - target) < abs(sum - target) {
                    sum += letters(parts[parts.count - 1 - count])
                    count += 1
                }
                let words = Array(parts.suffix(count))
                for _ in 0..<echo.times { parts += words }
            }
            if !parts.isEmpty { romajiResult[key] = parts.joined(separator: " ") }
        }
        return (romajiResult, translationResult, continues, matched, total)
    }

    /// A phrase repeated at the end of a line after a space or 、, as sung (見たいだけ 見たいだけ).
    private struct Echo {
        var text: String
        var characters: [Character]
        var times: Int
    }

    /// The line without the phrases at its end that repeat what comes right before them.
    private static func withoutEcho(_ line: String) -> (String, Echo?) {
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "、,"))
        func trimmedEnd(_ text: String) -> String {
            var text = text
            while let last = text.unicodeScalars.last, separators.contains(last) { text.unicodeScalars.removeLast() }
            return text
        }
        var body = trimmedEnd(line)
        var echo: Echo?
        while let split = body.rangeOfCharacter(from: separators, options: .backwards) {
            let tail = String(body[split.upperBound...])
            let head = trimmedEnd(String(body[..<split.lowerBound]))
            let tailKey = keyed(tail).characters, headKey = keyed(head).characters
            guard tailKey.count >= 2, headKey.count >= tailKey.count, headKey.suffix(tailKey.count).elementsEqual(tailKey),
                  echo.map({ $0.characters == tailKey }) ?? true else { break }
            echo = Echo(text: tail, characters: tailKey, times: (echo?.times ?? 0) + 1)
            body = head
        }
        return echo == nil ? (line, nil) : (body, echo)
    }

    /// Where a song line sits in UtaTime's text: `start..<end` in the stream, and how many of the
    /// line's own characters at the start (`head`) and end (`tail`) UtaTime doesn't have.
    private struct Hit {
        var start: Int, end: Int, head = 0, tail = 0
    }

    /// Finds a song line in UtaTime's text: word for word from where the last line ended, else word
    /// for word anywhere (a repeat UtaTime writes once), else the closest match a little way on
    /// from the last line (another kanji for the same word, a kana more or less like 書いている
    /// and 書いてる, a few characters UtaTime leaves out at the ends), else the closest anywhere.
    private static func locate(_ needle: [Character], in stream: [Character], from cursor: Int) -> Hit? {
        let count = needle.count
        if let start = firstIndex(of: needle, in: stream, from: cursor) ?? firstIndex(of: needle, in: stream, from: 0) {
            return Hit(start: start, end: start + count)
        }
        // Too short to tell a near miss from another line.
        guard count >= 4 else { return nil }
        let near = min(cursor, stream.count)..<min(stream.count, cursor + count * 2 + 200)
        if let hit = closest(needle, in: stream, range: near, allowed: min(6, count / 3)) { return hit }
        return count >= 6 ? closest(needle, in: stream, range: 0..<stream.count, allowed: min(4, count / 4)) : nil
    }

    /// The place in `stream[range]` that `needle` fits with the fewest characters changed, missing
    /// or extra (edit distance, with the stream free to start and end anywhere), when that's no
    /// more than `allowed`. The earliest such place wins.
    private static func closest(_ needle: [Character], in stream: [Character], range: Range<Int>, allowed: Int) -> Hit? {
        let n = needle.count, m = range.count
        guard n > 0, m > 0, allowed > 0 else { return nil }
        let width = m + 1
        // cost[i * width + j]: the fewest edits for the needle's first i characters ending at the
        // range's character j.
        var cost = [Int32](repeating: 0, count: (n + 1) * width)
        for i in 1...n {
            cost[i * width] = Int32(i)
            let character = needle[i - 1]
            var rowBest = Int32.max
            for j in 1...m {
                let same: Int32 = stream[range.lowerBound + j - 1] == character ? 0 : 1
                let value = min(cost[(i - 1) * width + j - 1] + same, cost[(i - 1) * width + j] + 1, cost[i * width + j - 1] + 1)
                cost[i * width + j] = value
                rowBest = min(rowBest, value)
            }
            // A row's best never gets better further down.
            if rowBest > Int32(allowed) { return nil }
        }
        var bestEnd = 0, best = Int32.max
        for j in 1...m where cost[n * width + j] < best {
            best = cost[n * width + j]
            bestEnd = j
        }
        guard best <= Int32(allowed) else { return nil }
        // Back through the table: which of the needle's characters line up with the stream (same
        // or changed) and which are the needle's own. Its own are preferred to a changed one where
        // both cost the same, so a few extra characters at an end stay the line's (read by this
        // app) instead of taking in the neighbouring line's.
        var aligned: [Int?] = Array(repeating: nil, count: n)
        var i = n, j = bestEnd
        while i > 0 {
            let here = cost[i * width + j]
            if j > 0, needle[i - 1] == stream[range.lowerBound + j - 1], here == cost[(i - 1) * width + j - 1] {
                aligned[i - 1] = range.lowerBound + j - 1
                i -= 1; j -= 1
            } else if here == cost[(i - 1) * width + j] + 1 {
                i -= 1
            } else if j > 0, here == cost[(i - 1) * width + j - 1] + 1 {
                aligned[i - 1] = range.lowerBound + j - 1
                i -= 1; j -= 1
            } else {
                j -= 1
            }
        }
        guard let firstAligned = aligned.firstIndex(where: { $0 != nil }),
              let lastAligned = aligned.lastIndex(where: { $0 != nil }),
              let start = aligned[firstAligned], let last = aligned[lastAligned] else { return nil }
        return Hit(start: start, end: last + 1, head: firstAligned, tail: n - 1 - lastAligned)
    }

    private static func firstIndex(of needle: [Character], in haystack: [Character], from start: Int) -> Int? {
        guard !needle.isEmpty, needle.count <= haystack.count, start <= haystack.count - needle.count else { return nil }
        let first = needle[0], last = haystack.count - needle.count
        var index = start
        outer: while index <= last {
            if haystack[index] == first {
                for offset in 1..<needle.count where haystack[index + offset] != needle[offset] {
                    index += 1
                    continue outer
                }
                return index
            }
            index += 1
        }
        return nil
    }

    /// Song page paths for this title from the artist's page, whose address is guessed from the
    /// artist's name in romaji (ヨルシカ → /lyrics/yorushika/), in both name orders.
    private static func fromArtistPage(title: String, artist: String) async throws -> [String] {
        // The main artist only ("ヨルシカ, suis" or "A feat. B" → the first).
        let main = artist.components(separatedBy: CharacterSet(charactersIn: ",、&＆/／×"))
            .first?.components(separatedBy: " feat").first?.components(separatedBy: " ft.").first?
            .trimmingCharacters(in: .whitespaces) ?? artist
        var names: [String] = []
        if main.allSatisfy(\.isASCII) { names.append(main) }
        if let romaji = Romaji.of(main) { names.append(romaji) }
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
            guard let html = try await artistPage(slug) else { continue }
            // Each song is a link to /lyrics/<slug>/<song>/ whose text includes its title.
            let pattern = #"<a[^>]+href=["'](?:https?://www\.utatime\.com)?(/lyrics/"# + NSRegularExpression.escapedPattern(for: slug)
                + #"/[^/"']+/)["'][^>]*>(.*?)</a>"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators, .caseInsensitive]) else { continue }
            var exact: [String] = [], partial: [String] = []
            for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
                guard let pathRange = Range(match.range(at: 1), in: html), let textRange = Range(match.range(at: 2), in: html) else { continue }
                let path = String(html[pathRange]), text = Musixmatch.key(plainText(String(html[textRange])))
                if path.hasSuffix("/english/") || text.isEmpty { continue }
                // The tag's title may carry extras ("ヒッチコック (Remastered)"), or the site's may.
                if text == wanted { exact.append(path) }
                else if text.contains(wanted) || (text.count >= 2 && wanted.contains(text)) { partial.append(path) }
            }
            let found = Array(NSOrderedSet(array: exact + partial)) as? [String] ?? []
            log("artist page /lyrics/\(slug)/: \(found.isEmpty ? "no song titled \(title)" : found.joined(separator: ", "))")
            if !found.isEmpty { return found }
        }
        return []
    }

    /// Artist pages read this session, so a run of songs by one artist asks for it once.
    private static let artistPages = NSCache<NSString, NSString>()

    /// An artist's page, or nil when there's no artist at that address.
    private static func artistPage(_ slug: String) async throws -> String? {
        if let cached = artistPages.object(forKey: slug as NSString) { return cached.length == 0 ? nil : cached as String }
        guard let url = URL(string: base + "/lyrics/\(slug)/") else { return nil }
        let html = try await page(url)
        artistPages.setObject((html ?? "") as NSString, forKey: slug as NSString)
        return html
    }

    /// The blocks of a /global/ page by their id (Romaji, Original, English, …), each its
    /// <span class="line-text"> lines, blank lines kept, so the blocks line up one to one.
    private static func panels(in html: String) -> [(id: String, lines: [String])] {
        guard let regex = try? NSRegularExpression(pattern: #"<div[^>]*\bclass="contents[^"]*"[^>]*>"#) else { return [] }
        let starts = regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap { Range($0.range, in: html) }
        var result: [(String, [String])] = []
        for (index, start) in starts.enumerated() {
            let tag = String(html[start])
            guard let id = matches(#"\bid="([^"]+)""#, in: tag).first else { continue }
            let end = index + 1 < starts.count ? starts[index + 1].lowerBound : html.endIndex
            let lines = matches(#"<span class="line-text">(.*?)</span>"#, in: String(html[start.upperBound..<end])).map(plainText)
            if lines.count >= 2 { result.append((id, lines)) }
        }
        return result
    }

    /// A translation lined up with the Japanese: the same lines, or the same apart from blank
    /// lines at the ends.
    private static func linedUp(_ translation: [String], with japanese: [String]) -> [String]? {
        if translation.count == japanese.count { return translation }
        func trimmed(_ lines: [String]) -> ArraySlice<String> {
            var slice = lines[...]
            while slice.first?.isEmpty == true { slice = slice.dropFirst() }
            while slice.last?.isEmpty == true { slice = slice.dropLast() }
            return slice
        }
        let ja = trimmed(japanese), tr = trimmed(translation)
        guard ja.count == tr.count else { return nil }
        var result = Array(repeating: "", count: japanese.count)
        for (offset, line) in tr.enumerated() { result[ja.startIndex + offset] = line }
        return result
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
