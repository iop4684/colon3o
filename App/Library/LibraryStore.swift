import Combine
import Foundation
import Observation
import SoulseekKit
import UIKit
import UniformTypeIdentifiers

/// Everything under Documents/Music. The folder is visible in the Files app, so music can also
/// be dropped in by hand; downloads and imports land there too.
@MainActor
@Observable
final class LibraryStore {
    /// What the last scan found, replaced in one go. Views reach it through the properties below,
    /// which all watch `scanRevision`: songs and albums count as equal when their id is, so watching
    /// the lists themselves would miss edited titles.
    private struct Contents {
        var tracks: [Track] = []
        var albums: [Album] = []
        var items: [LibraryItem] = []
        var artists: [ArtistEntry] = []
        var tracksByID: [String: Track] = [:]
        var albumsByID: [String: Album] = [:]
        var albumByTrack: [String: Album] = [:]
        var artistsByName: [String: ArtistEntry] = [:]
    }
    @ObservationIgnored private var storage = Contents()
    private var contents: Contents {
        _ = scanRevision
        return storage
    }
    var tracks: [Track] { contents.tracks }
    var albums: [Album] { contents.albums }
    var items: [LibraryItem] { contents.items }
    var artists: [ArtistEntry] { contents.artists }
    private(set) var isScanning = false
    private(set) var isImporting = false
    /// Bumped when cover art may have changed, so artwork views reload.
    private(set) var artworkRevision = 0
    /// Bumped when a scan changed the library, so lookup tables built from `tracks` know when to rebuild.
    private(set) var scanRevision = 0
    /// Sent after every scan, also one that found nothing new.
    @ObservationIgnored let scanFinished = PassthroughSubject<Void, Never>()

    let root: URL
    @ObservationIgnored var onSharesChanged: (([LocalShare]) -> Void)?

    @ObservationIgnored private var cache: [String: CachedEntry] = [:]
    @ObservationIgnored private var rescanQueued = false
    /// Songs whose cached tags must be read again on the next scan (after Edit Info, which keeps
    /// the file's date, so the cache can't tell on its own).
    @ObservationIgnored private var staleIDs: Set<String> = []
    @ObservationIgnored private var scanWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var rescanSoonScheduled = false
    /// Album id → its grouping key, as `AlbumMerges` stores them.
    @ObservationIgnored private var albumKeys: [String: String] = [:]
    @ObservationIgnored private var albumMerges = AlbumMerges.load()
    /// The merges what's shown was built with.
    @ObservationIgnored private var shownMerges: AlbumMerges?
    /// A scan that suddenly found no songs at all, waiting to be confirmed by another.
    @ObservationIgnored private var suspiciousEmptyScans = 0
    @ObservationIgnored private var retryScheduled = false

    nonisolated private static var cacheURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("library-cache-v2.json")  // v2: adds MusicBrainz IDs, forces one re-read
    }

    nonisolated static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "mp4", "aac", "alac", "flac", "wav", "aif", "aiff", "caf"]
    nonisolated static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "heic"]
    /// Files that travel with the music but aren't songs: covers and synced lyrics.
    nonisolated static let sidecarExtensions: Set<String> = imageExtensions.union(["lrc"])

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        root = documents.appendingPathComponent("Music", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Self.cacheURL),
           let decoded = try? JSONDecoder().decode([String: CachedEntry].self, from: data) {
            cache = decoded
        }
        // While the iPhone is locked its files can be unreadable; when they come back, look again
        // (songs, and covers that couldn't be read in the meantime).
        // A sharper cover from Apple replaced a small one: redraw covers (once per burst).
        NotificationCenter.default.addObserver(forName: ArtworkStore.upgradedNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleArtworkRefresh() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.filesBecameReadable() }
        }
    }

    private func filesBecameReadable() {
        rescan()
        Task {
            await ArtworkStore.shared.forgetMisses()
            self.artworkRevision += 1
        }
    }

    /// Tries a scan again shortly (or as soon as the phone is unlocked).
    private func scheduleRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self.retryScheduled = false
            self.rescan()
        }
    }

    /// A file's or folder's path inside the Music folder ("" for the Music folder itself).
    func relativePath(of url: URL) -> String {
        let rootPath = root.standardizedFileURL.path, path = url.standardizedFileURL.path
        if path == rootPath { return "" }
        return path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : url.lastPathComponent
    }

    func bumpArtwork() { artworkRevision += 1 }

    @ObservationIgnored private var artworkRefreshScheduled = false
    private func scheduleArtworkRefresh() {
        guard !artworkRefreshScheduled else { return }
        artworkRefreshScheduled = true
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            self.artworkRefreshScheduled = false
            self.artworkRevision += 1
        }
    }

    // MARK: Lookup

    func track(id: String) -> Track? { contents.tracksByID[id] }
    func album(id: String) -> Album? { contents.albumsByID[id] }
    func album(containing track: Track) -> Album? { contents.albumByTrack[track.id] }

    func artist(named name: String) -> ArtistEntry? { contents.artistsByName[name] }

    /// The library song stored at a file URL (e.g. a finished download), if any.
    func track(at url: URL) -> Track? {
        let rootPath = root.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(rootPath) else { return nil }
        var relative = String(path.dropFirst(rootPath.count))
        if relative.hasPrefix("/") { relative.removeFirst() }
        return contents.tracksByID[relative]
    }

    /// Best artwork for a track: its own custom cover if one was set, else its album's when it
    /// has one, so covers stay consistent.
    func artwork(for track: Track) -> ArtworkSource {
        if customTrackArt.contains(track.id) { return .track(track) }
        return contents.albumByTrack[track.id].map { .album($0) } ?? .track(track)
    }

    // MARK: Custom artwork

    /// Songs with their own picked cover (albums don't need tracking: their override is found by key).
    private(set) var customTrackArt: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "customTrackArt") ?? [])

    func setCustomArtwork(_ data: Data, for target: ArtworkTarget) async -> Bool {
        guard await ArtworkStore.shared.setOverride(data, for: target.source) else { return false }
        if case let .track(track) = target {
            customTrackArt.insert(track.id)
            UserDefaults.standard.set(Array(customTrackArt), forKey: "customTrackArt")
        }
        artworkRevision += 1
        return true
    }

    func removeCustomArtwork(for target: ArtworkTarget) async {
        await ArtworkStore.shared.removeOverride(for: target.source)
        if case let .track(track) = target {
            customTrackArt.remove(track.id)
            UserDefaults.standard.set(Array(customTrackArt), forKey: "customTrackArt")
        }
        artworkRevision += 1
    }

    func hasCustomArtwork(_ target: ArtworkTarget) -> Bool {
        _ = artworkRevision  // looked up again when a picture is chosen or removed
        return ArtworkStore.hasOverride(for: target.source)
    }

    // MARK: Lyrics files

    /// "Song.flac" → "Song.lrc" in the same folder.
    nonisolated static func lyricsURL(for track: Track) -> URL {
        track.url.deletingPathExtension().appendingPathExtension("lrc")
    }

    /// Copies a picked .lrc/.txt next to the song so it's used instead of LRCLIB.
    func importLyrics(from source: URL, for track: Track) -> Bool {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: source), !data.isEmpty, data.count < 2_000_000 else { return false }
        return (try? data.write(to: Self.lyricsURL(for: track), options: .atomic)) != nil
    }

    /// Saves lyrics picked in the app as the song's .lrc.
    func saveLyrics(_ text: String, for track: Track) -> Bool {
        (try? Data(text.utf8).write(to: Self.lyricsURL(for: track), options: .atomic)) != nil
    }

    func removeLyricsFile(for track: Track) {
        try? FileManager.default.removeItem(at: Self.lyricsURL(for: track))
    }

    // MARK: Scanning

    func rescan() {
        guard !isScanning else {
            rescanQueued = true
            return
        }
        // Locked phone: the files may be unreadable, and a scan would see an empty library.
        // filesBecameReadable() scans once they're back.
        guard UIApplication.shared.isProtectedDataAvailable else {
            Diagnostics.shared.log("Library scan put off: files are locked", category: "library")
            return
        }
        isScanning = true
        let root = self.root
        var known = cache
        for id in staleIDs { known[id] = nil }
        staleIDs = []
        let merges = albumMerges

        Task.detached(priority: .utility) {
            let result = await Self.scan(root: root, cache: known, merges: merges)
            await MainActor.run { self.apply(result) }
        }
    }

    /// A rescan a moment from now. Files that finish downloading close together (an album)
    /// share one scan instead of each starting their own.
    func rescanSoon() {
        guard !rescanSoonScheduled else { return }
        rescanSoonScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard let self else { return }
            self.rescanSoonScheduled = false
            self.rescan()
        }
    }

    private func apply(_ result: ScanResult) {
        // Never trade a library for an empty scan that may only mean the folder couldn't be read
        // (phone locked, storage busy). Keep what's shown and look again; a second empty scan with
        // the folder readable means the songs really are gone.
        let looksWrong = result.listingFailed || (result.tracks.isEmpty && !tracks.isEmpty
            && (suspiciousEmptyScans == 0 || !UIApplication.shared.isProtectedDataAvailable))
        if looksWrong {
            // Once per streak: the retries every few seconds would otherwise fill the log.
            if suspiciousEmptyScans == 0 || Diagnostics.isDetailed {
                Diagnostics.shared.log("Library scan found \(result.tracks.count) songs (folder readable: \(!result.listingFailed), "
                                   + "files unlocked: \(UIApplication.shared.isProtectedDataAvailable)); keeping the "
                                   + "\(tracks.count) already shown and trying again", category: "library")
            }
            suspiciousEmptyScans += 1
            isScanning = false
            rescanQueued = false
            scheduleRetry()
            return
        }
        suspiciousEmptyScans = 0
        // Albums, artists and the lookup tables were built by the scan, off the main thread.
        // Most scans (each time the app opens, for one) find exactly what's shown already: nothing
        // is replaced then, so no list is sorted or drawn again.
        let changed = scanRevision == 0 || !result.sameFiles || shownMerges != result.merges
        if changed {
            cache = result.cache
            shownMerges = result.merges
            storage = Contents(tracks: result.tracks, albums: result.albums, items: result.items, artists: result.artists,
                               tracksByID: result.tracksByID, albumsByID: result.albumsByID, albumByTrack: result.albumByTrack,
                               artistsByName: Dictionary(result.artists.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first }))
            albumKeys = result.albumKeys
            scanRevision += 1
        }
        isScanning = false
        if changed { onSharesChanged?(result.shares) }
        scanFinished.send()
        // New folders may have brought cover files; let artwork views look again.
        Task {
            await ArtworkStore.shared.forgetFolderListings()
            self.artworkRevision += 1
        }

        if changed {
            let snapshot = result.cache
            Task.detached(priority: .background) {
                if let data = try? JSONEncoder().encode(snapshot) {
                    try? data.write(to: Self.cacheURL, options: .atomic)
                }
            }
        }

        if rescanQueued {
            rescanQueued = false
            rescan()
        } else {
            let waiters = scanWaiters
            scanWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    /// Reads these songs' tags again (after they were edited) and returns once the library shows them.
    func reread(_ changed: [Track]) async {
        staleIDs.formUnion(changed.map(\.id))
        await withCheckedContinuation { continuation in
            scanWaiters.append(continuation)
            rescan()
        }
    }

    private struct ScanResult: Sendable {
        let tracks: [Track]
        let shares: [LocalShare]
        let cache: [String: CachedEntry]
        var albums: [Album] = []
        var items: [LibraryItem] = []
        var artists: [ArtistEntry] = []
        var tracksByID: [String: Track] = [:]
        var albumsByID: [String: Album] = [:]
        var albumByTrack: [String: Album] = [:]
        var albumKeys: [String: String] = [:]
        /// The Music folder couldn't be listed at all.
        var listingFailed = false
        /// Every file and tag is as it was in the cache the scan started from.
        var sameFiles = false
        /// The merges the albums were put together with.
        var merges: AlbumMerges?
    }

    private nonisolated static func scan(root: URL, cache: [String: CachedEntry], merges: AlbumMerges) async -> ScanResult {
        guard (try? FileManager.default.contentsOfDirectory(atPath: root.path)) != nil else {
            return ScanResult(tracks: [], shares: [], cache: cache, listingFailed: true)
        }
        let files = audioFiles(in: root)
        var newCache: [String: CachedEntry] = [:]
        var tracks: [Track] = []
        var shares: [LocalShare] = []

        // Read new files a few at a time; cached ones are free.
        var pending: [(FileEntry, Int)] = []
        var infos = [TrackInfo?](repeating: nil, count: files.count)
        for (index, file) in files.enumerated() {
            if let cached = cache[file.relativePath], cached.size == file.size, cached.modified == file.modified {
                infos[index] = cached.info
            } else {
                pending.append((file, index))
            }
        }
        for chunkStart in stride(from: 0, to: pending.count, by: 4) {
            let chunk = pending[chunkStart..<min(chunkStart + 4, pending.count)]
            await withTaskGroup(of: (Int, TrackInfo).self) { group in
                for (file, index) in chunk {
                    group.addTask {
                        let info = await MetadataReader.read(url: file.url)
                        return (index, info)
                    }
                }
                for await (index, info) in group { infos[index] = info }
            }
        }

        for (index, file) in files.enumerated() {
            let info = infos[index] ?? TrackInfo()
            newCache[file.relativePath] = CachedEntry(size: file.size, modified: file.modified, info: info)
            let fallbackTitle = file.url.deletingPathExtension().lastPathComponent
            tracks.append(Track(
                id: file.relativePath,
                url: file.url,
                title: info.title ?? fallbackTitle,
                artist: info.artist ?? info.albumArtist ?? "Unknown Artist",
                albumArtist: info.albumArtist,
                album: info.album,
                trackNumber: info.trackNumber,
                discNumber: info.discNumber,
                year: info.year,
                duration: info.duration,
                addedAt: Date(timeIntervalSince1970: file.modified),
                isSpatial: info.isSpatial,
                hasEmbeddedArt: info.hasEmbeddedArt,
                musicBrainzAlbumID: info.musicBrainzAlbumID))
            let virtualPath = (["colon3"] + file.relativePath.split(separator: "/").map(String.init)).joined(separator: "\\")
            shares.append(LocalShare(virtualPath: virtualPath, url: file.url, size: UInt64(max(file.size, 0))))
        }
        let grouped = group(tracks, root: root, merges: merges)
        var albumByTrack: [String: Album] = [:]
        for album in grouped.albums {
            for track in album.tracks { albumByTrack[track.id] = album }
        }
        return ScanResult(
            tracks: tracks, shares: shares, cache: newCache,
            albums: grouped.albums, items: grouped.items, artists: grouped.artists,
            tracksByID: Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            albumsByID: Dictionary(grouped.albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }),
            albumByTrack: albumByTrack,
            albumKeys: grouped.keys,
            sameFiles: newCache == cache,
            merges: merges)
    }

    private struct FileEntry: Sendable {
        let url: URL
        let relativePath: String
        let size: Int64
        let modified: Double
    }

    private nonisolated static func audioFiles(in root: URL) -> [FileEntry] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return [] }
        let rootPath = root.standardizedFileURL.path
        var found: [FileEntry] = []
        for case let url as URL in enumerator {
            guard audioExtensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }
            let fullPath = url.standardizedFileURL.path
            var relative = fullPath.hasPrefix(rootPath) ? String(fullPath.dropFirst(rootPath.count)) : url.lastPathComponent
            if relative.hasPrefix("/") { relative.removeFirst() }
            found.append(FileEntry(url: url, relativePath: relative, size: Int64(values.fileSize ?? 0),
                                   modified: values.contentModificationDate?.timeIntervalSince1970 ?? 0))
        }
        return found
    }

    // MARK: Grouping

    /// Disc, then track number, then file name.
    private nonisolated static func albumOrder(_ lhs: Track, _ rhs: Track) -> Bool {
        if (lhs.discNumber ?? 1) != (rhs.discNumber ?? 1) { return (lhs.discNumber ?? 1) < (rhs.discNumber ?? 1) }
        if let left = lhs.trackNumber, let right = rhs.trackNumber, left != right { return left < right }
        return lhs.url.lastPathComponent.localizedStandardCompare(rhs.url.lastPathComponent) == .orderedAscending
    }

    /// A grouping key with the Music folder written as "~", and back.
    private nonisolated static func portableKey(_ key: String, rootPath: String) -> String {
        let prefix = "folder:" + rootPath
        return key.hasPrefix(prefix) ? "folder:~" + String(key.dropFirst(prefix.count)) : key
    }

    private nonisolated static func localKey(_ key: String, rootPath: String) -> String {
        let prefix = "folder:~"
        return key.hasPrefix(prefix) ? "folder:" + rootPath + String(key.dropFirst(prefix.count)) : key
    }

    /// The songs of merged albums as one tracklist. When the albums' track numbers clash (two
    /// discs kept as separate albums, an album and its bonus disc) each becomes its own disc,
    /// after the ones before it; otherwise the numbers already say where every song goes.
    private nonisolated static func mergedOrder(_ parts: [[Track]]) -> [Track] {
        var seen = Set<String>()
        var clash = false
        for part in parts {
            let numbers = Set(part.compactMap { track -> String? in
                guard let number = track.trackNumber else { return nil }
                return "\(track.discNumber ?? 1).\(number)"
            })
            if !seen.isDisjoint(with: numbers) { clash = true }
            seen.formUnion(numbers)
        }
        guard clash else { return parts.flatMap { $0 }.sorted(by: albumOrder) }

        var result: [Track] = []
        var discsBefore = 0
        for part in parts {
            var highest = discsBefore
            for original in part {
                var track = original
                let disc = (original.discNumber ?? 1) + discsBefore
                track.discNumber = disc
                highest = max(highest, disc)
                result.append(track)
            }
            discsBefore = highest
        }
        return result
    }

    private nonisolated static func group(_ tracks: [Track], root: URL, merges: AlbumMerges)
        -> (albums: [Album], items: [LibraryItem], artists: [ArtistEntry], keys: [String: String]) {
        let rootPath = root.standardizedFileURL.path
        let audioPerFolder = Dictionary(grouping: tracks, by: { $0.folder.standardizedFileURL.path }).mapValues(\.count)

        var albumTracks: [String: [Track]] = [:]
        var albumTitles: [String: String] = [:]
        var singles: [Track] = []

        for track in tracks {
            let folderPath = track.folder.standardizedFileURL.path
            if let album = track.album?.trimmingCharacters(in: .whitespaces), !album.isEmpty {
                let owner = (track.albumArtist?.lowercased()).map { "artist:" + $0 } ?? "folder:" + folderPath
                let key = owner + "|" + album.lowercased()
                albumTracks[key, default: []].append(track)
                albumTitles[key] = album
            } else if folderPath != rootPath, (audioPerFolder[folderPath] ?? 0) >= 2 {
                let key = "folder:" + folderPath
                albumTracks[key, default: []].append(track)
                albumTitles[key] = track.folder.lastPathComponent
            } else {
                singles.append(track)
            }
        }

        // Albums merged by hand: their songs go to the album that was kept.
        var mergedParts: [String: [[Track]]] = [:]
        if !merges.merges.isEmpty {
            var localKeys: [String: String] = [:]
            for key in albumTracks.keys { localKeys[portableKey(key, rootPath: rootPath)] = key }
            for merge in merges.merges {
                guard let sourceKey = localKeys[merge.source], let moved = albumTracks[sourceKey] else { continue }
                let targetKey = localKeys[merge.target] ?? localKey(merge.target, rootPath: rootPath)
                guard targetKey != sourceKey else { continue }
                albumTracks[sourceKey] = nil
                mergedParts[targetKey, default: []].append(moved.sorted(by: albumOrder))
                // The kept album's own songs may all be gone; it lives on through the merged ones.
                if albumTracks[targetKey] == nil { albumTracks[targetKey] = [] }
            }
        }

        var albums: [Album] = []
        var keys: [String: String] = [:]
        for (key, members) in albumTracks {
            let portable = portableKey(key, rootPath: rootPath)
            let own = members.sorted(by: albumOrder)
            let parts = mergedParts[key] ?? []
            let sorted = parts.isEmpty ? own : mergedOrder(([own] + parts).filter { !$0.isEmpty })
            guard !sorted.isEmpty else { continue }
            // Title, artist and year come from the kept album's own songs while it has any.
            let named = own.isEmpty ? sorted : own
            let artists = Set(named.map(\.artist))
            let artist = named.compactMap(\.albumArtist).first
                ?? (artists.count == 1 ? named[0].artist : "Various Artists")
            let id = MD5.hex(key)
            keys[id] = portable
            albums.append(Album(
                id: id,
                title: albumTitles[key] ?? merges.titles[portable] ?? "Unknown Album",
                artist: own.isEmpty ? (merges.artists[portable] ?? artist) : artist,
                year: named.compactMap(\.year).first,
                tracks: sorted,
                folder: named[0].folder,
                addedAt: sorted.map(\.addedAt).max() ?? .distantPast,
                mergedCount: parts.count))
        }
        albums.sort { SortKey.less($0.title, $1.title) }

        let items = albums.map(LibraryItem.album) + singles.map(LibraryItem.single)

        var artistAlbums: [String: [Album]] = [:]
        var artistSingles: [String: [Track]] = [:]
        for album in albums { artistAlbums[album.artist, default: []].append(album) }
        for single in singles { artistSingles[single.artist, default: []].append(single) }
        let names = Set(artistAlbums.keys).union(artistSingles.keys)
        let artists = names.sorted(by: SortKey.less).map { name in
            ArtistEntry(name: name,
                        albums: (artistAlbums[name] ?? []).sorted { ($0.year ?? 0, $0.title) > ($1.year ?? 0, $1.title) },
                        singles: (artistSingles[name] ?? []).sorted { SortKey.less($0.title, $1.title) })
        }
        return (albums, items, artists, keys)
    }

    // MARK: Merging albums

    /// Files the songs of `others` under `target`, which keeps its title, artist and cover.
    /// No file or tag is changed; `separate` undoes it.
    func merge(_ others: [Album], into target: Album) {
        guard let targetKey = albumKeys[target.id] else { return }
        var merges = albumMerges
        for album in others where album.id != target.id {
            guard let sourceKey = albumKeys[album.id], sourceKey != targetKey else { continue }
            // Albums that were merged into this one go along with it.
            for index in merges.merges.indices where merges.merges[index].target == sourceKey {
                merges.merges[index].target = targetKey
            }
            merges.merges.removeAll { $0.source == sourceKey }
            merges.merges.append(AlbumMerges.Merge(source: sourceKey, target: targetKey))
            merges.titles[sourceKey] = nil
            merges.artists[sourceKey] = nil
        }
        guard merges != albumMerges else { return }
        merges.titles[targetKey] = target.title
        merges.artists[targetKey] = target.artist
        albumMerges = merges
        merges.save()
        rescan()
    }

    /// Splits an album back into the ones that were merged into it.
    func separate(_ album: Album) {
        guard let key = albumKeys[album.id] else { return }
        var merges = albumMerges
        merges.merges.removeAll { $0.target == key }
        merges.titles[key] = nil
        merges.artists[key] = nil
        guard merges != albumMerges else { return }
        albumMerges = merges
        merges.save()
        rescan()
    }

    /// After a restore brought the merges back with the other settings.
    func reloadMerges() {
        let stored = AlbumMerges.load()
        guard stored != albumMerges else { return }
        albumMerges = stored
        rescan()
    }

    // MARK: Changes

    func delete(_ doomed: [Track]) {
        let fileManager = FileManager.default
        var folders = Set<URL>()
        for track in doomed {
            try? fileManager.removeItem(at: track.url)
            try? fileManager.removeItem(at: Self.lyricsURL(for: track))
            folders.insert(track.folder)
        }
        // Drop folders that no longer hold any audio (leftover covers included).
        for folder in folders where folder.standardizedFileURL != root.standardizedFileURL {
            let contents = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            let hasAudio = contents.contains { Self.audioExtensions.contains($0.pathExtension.lowercased()) }
            let hasSubfolders = contents.contains { $0.hasDirectoryPath }
            if !hasAudio, !hasSubfolders { try? fileManager.removeItem(at: folder) }
        }
        rescan()
    }

    /// Copies audio files (or whole folders, covers included) into the library. Returns how many
    /// audio files were added.
    func importItems(_ urls: [URL]) async -> Int {
        isImporting = true
        defer { isImporting = false }
        let root = self.root
        let added = await Task.detached(priority: .userInitiated) { () -> Int in
            var count = 0
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                count += Self.copyIntoLibrary(url, root: root)
            }
            return count
        }.value
        rescan()
        return added
    }

    private nonisolated static func copyIntoLibrary(_ url: URL, root: URL) -> Int {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }

        if isDirectory.boolValue {
            let destinationFolder = uniqueURL(root.appendingPathComponent(url.lastPathComponent, isDirectory: true))
            var count = 0
            guard let enumerator = fileManager.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else { return 0 }
            let sourcePath = url.resolvingSymlinksInPath().path
            for case let file as URL in enumerator {
                let ext = file.pathExtension.lowercased()
                let isAudio = audioExtensions.contains(ext)
                guard isAudio || sidecarExtensions.contains(ext) else { continue }
                let filePath = file.resolvingSymlinksInPath().path
                guard filePath.hasPrefix(sourcePath) else { continue }
                let relative = String(filePath.dropFirst(sourcePath.count))
                let destination = destinationFolder.appendingPathComponent(relative)
                try? fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if (try? fileManager.copyItem(at: file, to: destination)) != nil, isAudio { count += 1 }
            }
            return count
        }

        let ext = url.pathExtension.lowercased()
        if ext == "lrc" {
            // A loose .lrc goes next to the song with the same name, wherever it is.
            let base = url.deletingPathExtension().lastPathComponent.lowercased()
            guard let match = audioFiles(in: root).first(where: {
                $0.url.deletingPathExtension().lastPathComponent.lowercased() == base
            }) else { return 0 }
            let destination = match.url.deletingPathExtension().appendingPathExtension("lrc")
            try? fileManager.removeItem(at: destination)
            _ = try? fileManager.copyItem(at: url, to: destination)
            return 0
        }
        guard audioExtensions.contains(ext) else { return 0 }
        let folder = root.appendingPathComponent("Imported", isDirectory: true)
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = uniqueURL(folder.appendingPathComponent(url.lastPathComponent))
        return (try? fileManager.copyItem(at: url, to: destination)) != nil ? 1 : 0
    }

    private nonisolated static func uniqueURL(_ url: URL) -> URL {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        let folder = url.deletingLastPathComponent()
        var counter = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(counter)" : "\(base) \(counter).\(ext)"
            let candidate = folder.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
            counter += 1
        }
    }

    nonisolated static let importableTypes: [UTType] = [.audio, .mp3, .mpeg4Audio, .wav, .aiff, .folder]
        + [UTType(filenameExtension: "flac"), UTType(filenameExtension: "lrc")].compactMap { $0 }
}

struct CachedEntry: Codable, Sendable, Equatable {
    let size: Int64
    let modified: Double
    let info: TrackInfo
}
