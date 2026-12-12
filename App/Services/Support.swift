import Foundation
import Security

/// Password storage. Works with free-account sideloading (no extra entitlements needed).
enum Keychain {
    static let soulseekService = "colon3.soulseek"

    static func save(_ value: String, account: String, service: String = soulseekService) {
        delete(account: account, service: service)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecValueData: Data(value.utf8),
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlock,
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    static func load(account: String, service: String = soulseekService) -> String? {
        guard !account.isEmpty else { return nil }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(account: String, service: String = soulseekService) {
        guard !account.isEmpty else { return }
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum Formatting {
    static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Names in a list without the long beginning they all share ("Artist Album (Deluxe) 03 Song"
    /// becomes "03 Song"), so rows cut off at the end can still be told apart. Keyed by the full
    /// name; empty when there's nothing worth removing.
    static func withoutSharedStart(_ names: [String]) -> [String: String] {
        let unique = Array(Set(names))
        guard unique.count >= 2, var prefix = unique.first else { return [:] }
        for name in unique.dropFirst() { prefix = name.commonPrefix(with: prefix) }
        // Back to the end of a word, so a title isn't cut in the middle of one.
        let breaks = CharacterSet(charactersIn: " -_.()[]")
        guard let cut = prefix.unicodeScalars.lastIndex(where: { breaks.contains($0) }) else { return [:] }
        prefix = String(prefix.unicodeScalars[...cut])
        guard prefix.count >= 8 else { return [:] }
        let leading = CharacterSet(charactersIn: " -_.)]")
        var short: [String: String] = [:]
        for name in unique {
            guard name.hasPrefix(prefix) else { return [:] }
            let rest = String(name.dropFirst(prefix.count))
            let trimmed = String(rest.unicodeScalars.drop(while: { leading.contains($0) }))
            // Something has to be left of every name (more than a file extension).
            guard (trimmed as NSString).deletingPathExtension.count >= 2 else { return [:] }
            short[name] = trimmed
        }
        return short
    }

    /// Dashes and the like that separate an album or artist name from a song's name in file
    /// names, in their ASCII, typographic and full-width forms.
    static let nameSeparators = CharacterSet(charactersIn: "-‐‑‒–—―−－~〜～:：|｜")
    private static let nameOptions: String.CompareOptions = [.caseInsensitive, .widthInsensitive, .diacriticInsensitive]
    private static let bracketPairs: [Character: Character] = [
        "(": ")", "[": "]", "{": "}", "（": "）", "［": "］", "「": "」", "『": "』", "【": "】", "〔": "〕", "〈": "〉", "《": "》",
    ]

    /// The song's own name, without an album or artist name stuck to its start or end:
    /// "車窓 - エルマ", "ヨルシカ – 車窓", "車窓－エルマ", "車窓 (エルマ)" and "エルマ 〜 車窓" all become
    /// "車窓". Letter case, full/half width and accents don't matter, but there has to be a dash
    /// (or brackets) between them, so "Lovesong" on the album "Love" stays as it is, and so does a
    /// title track named like its album.
    static func songTitle(_ title: String, without names: [String]) -> String {
        let names = names
            .map { $0.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .sorted { $0.count > $1.count }
        var text = title.precomposedStringWithCanonicalMapping.trimmingCharacters(in: .whitespaces)
        guard !names.isEmpty else { return text }
        var changed = true
        while changed {
            changed = false
            for name in names {
                if let shorter = withoutName(name, in: text) {
                    text = shorter
                    changed = true
                }
            }
        }
        return text
    }

    /// `text` without `name` at its end or start (behind a separator or in brackets), or nil.
    private static func withoutName(_ name: String, in text: String) -> String? {
        let edges = CharacterSet.whitespaces.union(nameSeparators)
        func kept(_ rest: Substring) -> String? {
            let trimmed = rest.trimmingCharacters(in: edges)
            return trimmed.isEmpty ? nil : trimmed
        }
        func separated(_ rest: Substring, atEnd: Bool) -> Bool {
            let next = atEnd ? rest.last(where: { !$0.isWhitespace }) : rest.first(where: { !$0.isWhitespace })
            guard let next else { return false }
            return next.unicodeScalars.allSatisfy { nameSeparators.contains($0) }
        }

        // "Song - Album"
        if let range = text.range(of: name, options: nameOptions.union([.anchored, .backwards])) {
            let before = text[..<range.lowerBound]
            if separated(before, atEnd: true), let rest = kept(before) { return rest }
        }
        // "Album - Song"
        if let range = text.range(of: name, options: nameOptions.union(.anchored)) {
            let after = text[range.upperBound...]
            if separated(after, atEnd: false), let rest = kept(after) { return rest }
        }
        // "Song (Album)", "Song 「Album」"
        if let close = text.last, let open = bracketPairs.first(where: { $0.value == close })?.key,
           let openIndex = text.lastIndex(of: open) {
            let inner = text[text.index(after: openIndex)..<text.index(before: text.endIndex)]
            if inner.trimmingCharacters(in: .whitespaces).compare(name, options: nameOptions) == .orderedSame,
               let rest = kept(text[..<openIndex]) {
                return rest
            }
        }
        return nil
    }

    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: count), countStyle: .file)
    }

    static func speed(_ bytesPerSecond: UInt32) -> String {
        bytes(UInt64(bytesPerSecond)) + "/s"
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "--:--" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    /// "1 hr 12 min" / "42 minutes".
    static func longDuration(_ seconds: Double) -> String {
        let total = Int(seconds / 60)
        return total >= 60 ? "\(total / 60) hr \(total % 60) min" : "\(total) minute\(total == 1 ? "" : "s")"
    }

    /// "3.2 h" / "45 min" for listening totals.
    static func hours(_ seconds: Double) -> String {
        if seconds >= 3600 { return String(format: "%.1f h", seconds / 3600) }
        return "\(Int(seconds / 60)) min"
    }

    static func sampleRate(_ hertz: Double) -> String {
        guard hertz > 0 else { return "–" }
        return kilohertz(UInt32(hertz.rounded())) + " kHz"
    }

    static func kilohertz(_ hertz: UInt32) -> String {
        let value = Double(hertz) / 1000
        return value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }
}

/// User-facing switches, stored in UserDefaults so views can bind with @AppStorage.
enum AppSettings {
    static let artworkLookupKey = "artworkLookup"
    static let lyricsLookupKey = "lyricsLookup"
    static let scrobblingKey = "lastfmScrobbling"
    static let backgroundTransfersKey = "backgroundTransfers"
    static let transferActivityKey = "transferLiveActivity"
    static let showMissingKey = "showMissingSongs"
    /// Search results: fetch the rest of a folder (songs that didn't match) when one is opened.
    static let wholeFolderKey = "search.wholeFolder"
    static let musicBrainzKey = "musicBrainzLookup"
    static let autoplayKey = "autoplay"
    /// Defaults to off: autoplay may download songs it finds through Last.fm.
    static let autoplayLibraryOnlyKey = "autoplayLibraryOnly"
    /// Defaults to off: autoplay suggestions you don't have wait for you to tap Download.
    static let autoplayAutoDownloadKey = "autoplayAutoDownload"
    /// These three default to off.
    static let bitPerfectKey = "bitPerfect"
    static let seedingKey = "seedingMode"

    /// Use Apple's copy of a cover even when the song has its own (on by default).
    static let preferAppleArtworkKey = "artwork.preferApple"

    static var artworkLookupEnabled: Bool { flag(artworkLookupKey) }
    static var preferAppleArtwork: Bool { flag(artworkLookupKey) && flag(preferAppleArtworkKey) }
    static var lyricsLookupEnabled: Bool { flag(lyricsLookupKey) }
    static var scrobblingEnabled: Bool { flag(scrobblingKey) }
    static var seedingEnabled: Bool { UserDefaults.standard.bool(forKey: seedingKey) }

    /// Most switches default to on.
    static func flag(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: key) as? Bool ?? true
    }
}

enum HTTP {
    static let userAgent = "colon3/0.4 (https://github.com/AmineWallah/colon3)"

    static func formBody(_ parameters: [String: String]) -> Data {
        // ASCII-only unreserved set; CharacterSet.alphanumerics would let accented letters through raw.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        let body = parameters.map { key, value in
            let encodedKey = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let encodedValue = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(encodedKey)=\(encodedValue)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }
}
