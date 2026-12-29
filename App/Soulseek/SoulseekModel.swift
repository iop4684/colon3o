import Combine
import Foundation
import Observation
import Network
import SoulseekKit

/// A folder from one user's search results — usually an album.
struct FolderResult: Identifiable {
    let id: String
    let username: String
    let folder: String
    var files: [SharedFile]
    /// Image files seen in this folder (usually only when the search terms matched the folder name).
    var images: [SharedFile] = []
    let slotFree: Bool
    let speed: UInt32
    let queueLength: UInt32

    var name: String {
        let parts = folder.split(separator: "\\")
        return parts.last.map(String.init) ?? username
    }

    /// Parent folders, e.g. "Music\Artist" — helps tell same-named albums apart.
    var parentPath: String {
        folder.split(separator: "\\").dropLast().joined(separator: " › ")
    }

    var totalSize: UInt64 { files.reduce(0) { $0 + $1.size } }

    /// "artist album" guess for an online cover lookup.
    var coverQuery: String { CoverLookup.query(forFolderPath: folder) }

    var formatSummary: String {
        let extensions = Set(files.map { $0.fileExtension.uppercased() })
        var summary = extensions.sorted().joined(separator: "/")
        if let file = files.first(where: { $0.attributes.bitDepth != nil }),
           let depth = file.attributes.bitDepth, let rate = file.attributes.sampleRate {
            summary += " \(depth)/\(Formatting.kilohertz(rate))"
        } else if let bitrate = files.compactMap({ $0.attributes.bitrate }).max() {
            summary += " \(bitrate)k"
        }
        return summary
    }
}

struct DownloadItem: Identifiable {
    let id: DownloadID
    var state: DownloadState
    var received: UInt64
    var size: UInt64

    var filename: String { SharedFile(path: id.path, size: size).filename }
    var folderPath: String { SharedFile(path: id.path, size: size).folder }

    /// Cover images and .lrc lyrics fetched alongside albums; kept out of the downloads list.
    var isArtwork: Bool {
        LibraryStore.sidecarExtensions.contains(SharedFile(path: id.path, size: size).fileExtension)
    }

    var progress: Double {
        size > 0 ? min(1, Double(received) / Double(size)) : 0
    }

    var isActive: Bool {
        switch state {
        case .completed, .failed: return false
        default: return true
        }
    }
}

/// A file from a one-off "find this song" search (missing album tracks).
struct TrackCandidate: Identifiable {
    let username: String
    let file: SharedFile
    let slotFree: Bool
    let speed: UInt32
    let queueLength: UInt32
    var id: String { username + "|" + file.path }
}

struct UploadItem: Identifiable {
    let id: DownloadID
    var state: UploadState
    var sent: UInt64
    var size: UInt64

    var filename: String { SharedFile(path: id.path, size: size).filename }
    var progress: Double { size > 0 ? min(1, Double(sent) / Double(size)) : 0 }
    var isActive: Bool { state == .queued || state == .transferring }
}

@MainActor
final class DownloadBadge: ObservableObject {
    @Published var count = 0
}

/// The connection log, apart from SoulseekModel so a new line only redraws the Log screen, not
/// every screen that watches Soulseek (search results, albums, downloads).
@MainActor
final class SoulseekLog: ObservableObject {
    @Published fileprivate(set) var lines: [String] = []
}

@MainActor
@Observable
final class SoulseekModel {
    private(set) var connection: ClientState = .disconnected {
        didSet { connectionChanges.send(connection) }
    }
    /// Whether peers can connect to us (see PortSharing).
    private(set) var listenerStatus: ListenerStatus = .off {
        didSet { listenerChanges.send(listenerStatus) }
    }
    /// The connection and listener as they change, for what follows them outside the views.
    @ObservationIgnored let connectionChanges = CurrentValueSubject<ClientState, Never>(.disconnected)
    @ObservationIgnored let listenerChanges = CurrentValueSubject<ListenerStatus, Never>(.off)
    /// Sent whenever downloads, uploads or a playlist import change (see TransferMonitor).
    @ObservationIgnored let transfersChanged = PassthroughSubject<Void, Never>()
    private(set) var results: [FolderResult] = []
    private(set) var responseCount = 0
    private(set) var currentQuery = ""
    private(set) var downloads: [DownloadItem] = [] {
        didSet {
            let count = activeDownloadCount
            if downloadBadge.count != count { downloadBadge.count = count }
            transfersChanged.send()
        }
    }
    /// The Downloads tab's badge, apart from `downloads` (which changes with every progress
    /// update), so the root view doesn't redraw the whole app while files download.
    let downloadBadge = DownloadBadge()
    private(set) var uploads: [UploadItem] = [] {
        didSet { transfersChanged.send() }
    }
    private(set) var trackCandidates: [TrackCandidate] = []
    private(set) var isFindingTrack = false
    let log = SoulseekLog()
    var username: String = UserDefaults.standard.string(forKey: "username") ?? ""
    var audioOnly = true {
        didSet { rebuildResults() }
    }
    var filters = ResultFilters.load() {
        didSet {
            filters.save()
            rebuildResults()
        }
    }
    /// Folders found but hidden by the filters.
    private(set) var hiddenCount = 0
    /// The rest of a result's folder (what the search didn't match), by result id, once asked for.
    private(set) var folderListings: [String: FolderListing] = [:]
    /// Set by the playlist importer while it works, so the app stays awake in the background
    /// between downloads too (see TransferMonitor).
    var isImportingPlaylist = false {
        didSet { transfersChanged.send() }
    }
    /// Every download update, after `downloads` has been updated (the playlist importer follows
    /// its own downloads with this).
    let downloadEvents = PassthroughSubject<DownloadUpdate, Never>()

    let client: SoulseekClient
    let library: LibraryStore
    /// Set by the app; receives full folder listings for the missing-songs view.
    @ObservationIgnored weak var completeness: AlbumCompletenessStore?
    @ObservationIgnored weak var stats: StatsStore?

    @ObservationIgnored private var searchToken: UInt32?
    /// Searches made for someone else (the playlist importer), kept off the Search tab.
    @ObservationIgnored private var sideSearches: [UInt32: (SearchResponse) -> Void] = [:]
    @ObservationIgnored private var trackSearchToken: UInt32?
    @ObservationIgnored private var trackSearchTitle = ""
    @ObservationIgnored private var responses: [SearchResponse] = []
    @ObservationIgnored private var pendingResponses: [SearchResponse] = []
    @ObservationIgnored private var flushScheduled = false
    /// The results are being put together in the background, and whether to do it again afterwards
    /// because more answers came in or a filter changed meanwhile.
    @ObservationIgnored private var rebuilding = false
    @ObservationIgnored private var rebuildAgain = false
    /// Counts searches, so results put together for an earlier one are dropped.
    @ObservationIgnored private var searchNumber = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private var coverRequested = Set<String>()
    /// Album tags for missing songs being downloaded into an album ("username\npath" → tag → value),
    /// written into each file when it finishes so it joins that album, even when the peer tagged
    /// it differently or the album was renamed with Edit Info.
    @ObservationIgnored private var albumTagsForDownloads = UserDefaults.standard.dictionary(forKey: "missing.albumTags") as? [String: [String: String]] ?? [:]
    /// Byte counts of running transfers, held back and applied together twice a second.
    /// Every file reports about three times a second, and each change to `downloads` redraws
    /// every screen that watches this model, so a dozen files at once made the app stutter.
    @ObservationIgnored private var pendingDownloadProgress: [DownloadID: DownloadUpdate] = [:]
    @ObservationIgnored private var pendingUploadProgress: [DownloadID: UploadUpdate] = [:]
    @ObservationIgnored private var progressFlushScheduled = false

    init(library: LibraryStore) {
        self.library = library
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        client = SoulseekClient(downloadDirectory: library.root,
                                incompleteDirectory: support.appendingPathComponent("Incomplete", isDirectory: true))
        client.onEvent = { [weak self] event in self?.handle(event) }
        library.onSharesChanged = { [weak self] shares in self?.client.updateShares(shares) }
        // When the network comes back (after the phone was locked, a Wi-Fi switch, leaving a
        // dead zone), log in again straight away.
        pathMonitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.networkReturned() }
        }
        pathMonitor.start(queue: .main)
    }

    private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var retryDelay: Double = 3

    private func networkReturned() {
        guard started, connection != .loggedIn, connection != .connecting else { return }
        retryDelay = 3
        reconnectIfNeeded()
    }

    /// The connection dropped for a network reason ("Network is down" while the phone was locked,
    /// the server going away): try again after 3 s, then 6, 12… up to a minute, until logged in.
    /// Login problems (wrong password, logged in elsewhere) aren't retried.
    private func scheduleRetry(after message: String) {
        guard started, hasCredentials,
              message.hasPrefix("Can't reach server") || message.hasPrefix("Disconnected from server") else { return }
        retry?.cancel()
        let delay = retryDelay
        retryDelay = min(retryDelay * 2, 60)
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.reconnectIfNeeded()
        }
    }

    var hasCredentials: Bool {
        !username.isEmpty && Keychain.load(account: username) != nil
    }

    var isLoggedIn: Bool { connection == .loggedIn }

    var activeDownloadCount: Int { downloads.filter { $0.isActive && !$0.isArtwork }.count }
    var visibleDownloads: [DownloadItem] { downloads.filter { !$0.isArtwork } }

    func start() {
        guard !started else { return }
        started = true
        library.rescan()
        reconnectIfNeeded()
    }

    /// Set by Disconnect, until you log in again (also after a restart), so coming back to the app
    /// or to a network doesn't quietly reconnect.
    var isSignedOut: Bool { UserDefaults.standard.bool(forKey: Self.signedOutKey) }
    private static let signedOutKey = "soulseek.signedOut"

    func reconnectIfNeeded() {
        guard !isSignedOut else { return }
        switch connection {
        case .disconnected, .failed:
            guard hasCredentials, let password = Keychain.load(account: username) else { return }
            client.connect(username: username, password: password)
        case .connecting, .loggedIn:
            break
        }
    }

    func logIn(username: String, password: String) {
        let trimmed = username.trimmingCharacters(in: .whitespaces)
        // The saved password does for the same account.
        let password = password.isEmpty && trimmed == self.username ? Keychain.load(account: trimmed) ?? "" : password
        guard !trimmed.isEmpty, !password.isEmpty else { return }
        UserDefaults.standard.set(false, forKey: Self.signedOutKey)
        if trimmed != self.username { Keychain.delete(account: self.username) }
        self.username = trimmed
        UserDefaults.standard.set(trimmed, forKey: "username")
        Keychain.save(password, account: trimmed)
        client.connect(username: trimmed, password: password)
    }

    func logOut() {
        UserDefaults.standard.set(true, forKey: Self.signedOutKey)
        retry?.cancel()
        client.disconnect()
    }

    // MARK: Search

    func search(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isLoggedIn else { return }
        currentQuery = trimmed
        searchNumber += 1
        responses.removeAll()
        pendingResponses.removeAll()
        results.removeAll()
        hiddenCount = 0
        responseCount = 0
        folderListings.removeAll()
        searchToken = client.search(trimmed)
    }

    /// Separate from the main search so it doesn't replace what's on the Search tab.
    func findTrack(artist: String, title: String) {
        guard isLoggedIn else { return }
        trackCandidates = []
        trackSearchTitle = AlbumCompletenessStore.normalizeTitle(title)
        isFindingTrack = true
        let query = ResultFilters.terms("\(artist) \(title)").joined(separator: " ")
        trackSearchToken = client.search(query)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 25_000_000_000)
            self?.isFindingTrack = false
        }
    }

    /// A search whose results go to `onResponse` instead of the Search tab. Returns nil when not
    /// logged in. Call `endSideSearch` when done listening.
    func sideSearch(_ query: String, onResponse: @escaping (SearchResponse) -> Void) -> UInt32? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isLoggedIn else { return nil }
        let token = client.search(trimmed)
        sideSearches[token] = onResponse
        return token
    }

    func endSideSearch(_ token: UInt32) {
        sideSearches[token] = nil
    }

    private func addTrackCandidates(from response: SearchResponse) {
        let wanted = trackSearchTitle
        let matches = response.files.filter { file in
            guard LibraryStore.audioExtensions.contains(file.fileExtension) else { return false }
            let name = AlbumCompletenessStore.normalizeTitle((file.filename as NSString).deletingPathExtension)
            return wanted.isEmpty || name.contains(wanted)
        }
        guard !matches.isEmpty else { return }
        trackCandidates += matches.prefix(5).map {
            TrackCandidate(username: response.username, file: $0, slotFree: response.slotFree,
                           speed: response.averageSpeed, queueLength: response.queueLength)
        }
        trackCandidates.sort { lhs, rhs in
            if lhs.slotFree != rhs.slotFree { return lhs.slotFree }
            let left = lhs.file.attributes.bitDepth != nil ? 2_000 : Int(lhs.file.attributes.bitrate ?? 0)
            let right = rhs.file.attributes.bitDepth != nil ? 2_000 : Int(rhs.file.attributes.bitrate ?? 0)
            if left != right { return left > right }
            return lhs.speed > rhs.speed
        }
        if trackCandidates.count > 60 { trackCandidates.removeLast(trackCandidates.count - 60) }
    }

    func folder(withID id: String) -> FolderResult? {
        results.first { $0.id == id }
    }

    enum FolderListing: Equatable {
        case loading
        /// Songs in the folder that the search didn't return, sorted by name.
        case loaded([SharedFile])
        case failed
    }

    /// Asks the sharer for the whole folder, so songs that didn't match the search show up too.
    func loadWholeFolder(_ folder: FolderResult) {
        if case .loading = folderListings[folder.id] { return }
        if case .loaded = folderListings[folder.id] { return }
        folderListings[folder.id] = .loading
        client.browseFolder(username: folder.username, folder: folder.folder) { [weak self] files in
            guard let self else { return }
            guard let files else {
                self.folderListings[folder.id] = .failed
                return
            }
            self.completeness?.recordListing(username: folder.username, remoteFolder: folder.folder, files: files)
            let known = Set(folder.files.map(\.path))
            let others = files
                .filter { $0.folder == folder.folder && !known.contains($0.path) }
                // Same rule as the results: playable songs, or everything but pictures.
                .filter { self.audioOnly
                    ? LibraryStore.audioExtensions.contains($0.fileExtension)
                    : !LibraryStore.imageExtensions.contains($0.fileExtension) }
                .sorted { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
            self.folderListings[folder.id] = .loaded(others)
        }
    }

    private func flushResponses() {
        flushScheduled = false
        guard !pendingResponses.isEmpty else { return }
        responses += pendingResponses
        responseCount = responses.count
        pendingResponses.removeAll()
        rebuildResults()
    }

    /// Groups, filters and sorts everything found so far, away from the main thread: answers keep
    /// coming for half a minute and can hold tens of thousands of files, which froze scrolling
    /// twice a second when it was done there.
    private func rebuildResults() {
        guard !rebuilding else {
            rebuildAgain = true
            return
        }
        rebuilding = true
        let responses = self.responses, audioOnly = self.audioOnly, filters = self.filters
        let query = currentQuery, number = searchNumber
        Task { [weak self] in
            let built = await Task.detached(priority: .userInitiated) {
                Self.folders(from: responses, audioOnly: audioOnly, filters: filters, query: query)
            }.value
            guard let self else { return }
            self.rebuilding = false
            if number == self.searchNumber {
                self.hiddenCount = built.hidden
                self.results = built.results
            }
            if self.rebuildAgain {
                self.rebuildAgain = false
                self.rebuildResults()
            }
        }
    }

    nonisolated private static func folders(from responses: [SearchResponse], audioOnly: Bool, filters: ResultFilters,
                                            query: String) -> (results: [FolderResult], hidden: Int) {
        var folders: [String: FolderResult] = [:]
        var images: [String: [SharedFile]] = [:]
        for response in responses {
            for file in response.files where LibraryStore.imageExtensions.contains(file.fileExtension) {
                images[response.username + "|" + file.folder, default: []].append(file)
            }
            let files = audioOnly
                ? response.files.filter { LibraryStore.audioExtensions.contains($0.fileExtension) }
                : response.files
            for file in files {
                let key = response.username + "|" + file.folder
                if folders[key] == nil {
                    folders[key] = FolderResult(id: key, username: response.username, folder: file.folder, files: [],
                                                slotFree: response.slotFree, speed: response.averageSpeed,
                                                queueLength: response.queueLength)
                }
                folders[key]?.files.append(file)
            }
        }
        let all = folders.values.map { folder in
            var sorted = folder
            sorted.images = images[folder.id] ?? []
            sorted.files.sort { $0.filename.localizedStandardCompare($1.filename) == .orderedAscending }
            return sorted
        }
        let kept = all.filter { filters.accepts($0) }
        return (filters.ordered(kept, query: query), all.count - kept.count)
    }

    // MARK: Downloads

    func download(_ file: SharedFile, from username: String, knownImages: [SharedFile] = []) {
        client.download(username: username, file: file)
        if LibraryStore.audioExtensions.contains(file.fileExtension) {
            fetchCover(username: username, folder: file.folder, knownImages: knownImages)
        }
    }

    func downloadFolder(_ folder: FolderResult) {
        folder.files.forEach { client.download(username: folder.username, file: $0) }
        fetchCover(username: folder.username, folder: folder.folder, knownImages: folder.images)
    }

    /// Once per folder: asks the peer for the full listing, which gives the album's cover image
    /// (downloaded so the library has local art) and its complete tracklist (for missing songs).
    private func fetchCover(username: String, folder: String, knownImages: [SharedFile]) {
        let key = username + "|" + folder
        guard !coverRequested.contains(key) else { return }
        coverRequested.insert(key)

        client.browseFolder(username: username, folder: folder) { [weak self] files in
            guard let self else { return }
            if let files {
                self.completeness?.recordListing(username: username, remoteFolder: folder, files: files)
            }
            let images = (files ?? []).filter { $0.folder == folder && LibraryStore.imageExtensions.contains($0.fileExtension) }
            if let best = Self.bestCover(images.isEmpty ? knownImages : images) {
                self.client.download(username: username, file: best)
            }
            // Synced lyrics some rippers keep next to the music; tiny, so take them all.
            for lyrics in (files ?? []) where lyrics.folder == folder && lyrics.fileExtension == "lrc" && lyrics.size < 512_000 {
                self.client.download(username: username, file: lyrics)
            }
        }
    }

    /// Downloads a missing song straight into the album's existing folder.
    func downloadMissing(_ file: SharedFile, from username: String, into album: Album) {
        let tags = Self.albumTags(of: album)
        if !tags.isEmpty, TagWriter.canEdit(URL(fileURLWithPath: file.filename)) {
            albumTagsForDownloads[username + "\n" + file.path] = Dictionary(uniqueKeysWithValues: tags.map { ($0.key.rawValue, $0.value) })
            UserDefaults.standard.set(albumTagsForDownloads, forKey: "missing.albumTags")
        }
        client.download(username: username, file: file, libraryFolder: library.relativePath(of: album.folder))
    }

    /// The tags that decide which album a song lands in, as the album's songs have them. An empty
    /// value means none of them has that tag, so the new song shouldn't either.
    static func albumTags(of album: Album) -> TagChanges {
        var tags: TagChanges = [:]
        let titles = Set(album.tracks.map { $0.album ?? "" })
        if titles.count == 1, let title = titles.first { tags[.album] = title }
        let artists = Set(album.tracks.map { $0.albumArtist ?? "" })
        if artists.count == 1, let artist = artists.first { tags[.albumArtist] = artist }
        let years = Set(album.tracks.compactMap(\.year))
        if years.count == 1, let year = years.first { tags[.year] = String(year) }
        return tags
    }

    private func takeAlbumTags(for id: DownloadID) -> TagChanges? {
        guard let stored = albumTagsForDownloads.removeValue(forKey: id.username + "\n" + id.path) else { return nil }
        UserDefaults.standard.set(albumTagsForDownloads, forKey: "missing.albumTags")
        var tags: TagChanges = [:]
        for (key, value) in stored { if let field = TagField(rawValue: key) { tags[field] = value } }
        return tags
    }

    /// Writes the album's tags into a finished missing song, then rescans.
    private func applyAlbumTags(_ tags: TagChanges, to url: URL) {
        let library = self.library
        Task {
            let info = await MetadataReader.read(url: url)
            let changed = tags.filter { field, value in
                switch field {
                case .album: return (info.album ?? "") != value
                case .albumArtist: return (info.albumArtist ?? "") != value
                case .year: return info.year.map(String.init) != value && !value.isEmpty
                default: return false
                }
            }
            if !changed.isEmpty {
                do {
                    try await TagWriter.write(changed, to: url)
                    // TagWriter keeps a file's date, but this song is new: a fresh date also makes a
                    // scan that already saw the file read its tags again.
                    try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                } catch {
                    Diagnostics.shared.log("Couldn't tag \(url.lastPathComponent) for its album: \(error.localizedDescription)", category: "library")
                }
            }
            library.rescanSoon()
        }
    }

    static func bestCover(_ images: [SharedFile]) -> SharedFile? {
        let sized = images.filter { $0.size > 0 && $0.size < 15_000_000 }
        let fronts = sized.filter { !ArtworkStore.isNotFront(($0.filename as NSString).deletingPathExtension) }
        let usable = fronts.isEmpty ? sized : fronts
        // Several likely covers (cover.jpg and a small folder.jpg): the biggest file is the sharpest.
        let named = usable.filter { file in
            let name = (file.filename as NSString).deletingPathExtension.lowercased()
            return ["cover", "folder", "front", "album", "artwork"].contains { name.contains($0) }
        }
        if named.count > 1 { return named.max { $0.size < $1.size } }
        let preferred = ["cover", "folder", "front", "album", "artwork"]
        for name in preferred {
            if let match = usable.first(where: { ($0.filename as NSString).deletingPathExtension.lowercased() == name }) {
                return match
            }
        }
        for name in preferred {
            if let match = usable.first(where: { $0.filename.lowercased().contains(name) }) { return match }
        }
        return usable.count <= 3 ? usable.max { $0.size < $1.size } : nil
    }

    func retry(_ item: DownloadItem) { client.retry(item.id) }

    func cancel(_ item: DownloadItem) {
        remove([item.id])
    }

    /// Cancels anything still running and drops the entries. The client forgets them too, so the
    /// same file can be downloaded again later.
    func remove(_ ids: Set<DownloadID>) {
        for id in ids { client.cancel(id) }
        downloads.removeAll { ids.contains($0.id) }
    }

    /// Retries the failed ones among `ids`; returns how many.
    @discardableResult
    func retry(_ ids: Set<DownloadID>) -> Int {
        var count = 0
        for item in downloads where ids.contains(item.id) {
            if case .failed = item.state {
                client.retry(item.id)
                count += 1
            }
        }
        return count
    }

    func clearFinished() {
        remove(Set(downloads.filter { !$0.isActive }.map(\.id)))
        uploads.removeAll { !$0.isActive }
    }

    func clearCompleted() {
        remove(Set(downloads.filter { if case .completed = $0.state { return true } else { return false } }.map(\.id)))
    }

    func clearFailed() {
        remove(Set(downloads.filter { if case .failed = $0.state { return true } else { return false } }.map(\.id)))
    }

    func retryAllFailed() {
        retry(Set(downloads.map(\.id)))
    }

    func cancelAllActive() {
        remove(Set(downloads.filter(\.isActive).map(\.id)))
    }

    /// Finished downloads among `ids` that are songs in the library.
    func libraryTracks(for ids: Set<DownloadID>) -> [Track] {
        downloads.compactMap { item -> Track? in
            guard ids.contains(item.id), case let .completed(url) = item.state else { return nil }
            return library.track(at: url)
        }
    }

    func cancelAll(from username: String) {
        remove(Set(downloads.filter { $0.id.username == username }.map(\.id)))
    }

    func retryFailed(from username: String) {
        for item in downloads where item.id.username == username {
            if case .failed = item.state { client.retry(item.id) }
        }
    }

    var activeUploadCount: Int { uploads.filter(\.isActive).count }

    func state(of file: SharedFile, from username: String) -> DownloadState? {
        downloads.first { $0.id == DownloadID(username: username, path: file.path) }?.state
    }

    // MARK: Events

    private func handle(_ event: ClientEvent) {
        switch event {
        case let .state(state):
            connection = state
            if case let .failed(message) = state {
                appendLog(message)
                scheduleRetry(after: message)
            }
            if state == .loggedIn {
                retry?.cancel()
                retryDelay = 3
            }

        case let .searchResponse(response):
            if response.token == trackSearchToken {
                addTrackCandidates(from: response)
                return
            }
            if let handler = sideSearches[response.token] {
                handler(response)
                return
            }
            guard response.token == searchToken else { return }
            pendingResponses.append(response)
            if !flushScheduled {
                flushScheduled = true
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    self?.flushResponses()
                }
            }

        case let .download(update):
            let existing = downloads.firstIndex(where: { $0.id == update.id })
            // Only the byte count moved: keep it for the next flush.
            if update.state == .transferring, let existing, downloads[existing].state == .transferring {
                pendingDownloadProgress[update.id] = update
                scheduleProgressFlush()
                downloadEvents.send(update)
                return
            }
            pendingDownloadProgress[update.id] = nil
            if case .completed = update.state, !LibraryStore.sidecarExtensions.contains(SharedFile(path: update.id.path, size: 0).fileExtension) {
                let wasCompleted: Bool = {
                    guard let existing, case .completed = downloads[existing].state else { return false }
                    return true
                }()
                if !wasCompleted { stats?.recordDownload(bytes: update.size, from: update.id.username) }
            }
            if let existing {
                // One change to the published list, not three.
                var item = downloads[existing]
                item.state = update.state
                item.received = update.received
                item.size = update.size
                downloads[existing] = item
            } else {
                downloads.insert(DownloadItem(id: update.id, state: update.state,
                                              received: update.received, size: update.size), at: 0)
            }
            if case .completed = update.state {
                let ext = SharedFile(path: update.id.path, size: 0).fileExtension
                if ext == "lrc" {
                    // Sidecar lyrics: nothing to rescan, LyricsView looks for them when it opens.
                } else if LibraryStore.imageExtensions.contains(ext) {
                    let library = self.library
                    Task {
                        await ArtworkStore.shared.invalidateFolders()
                        library.bumpArtwork()
                    }
                } else if case let .completed(url) = update.state, let tags = takeAlbumTags(for: update.id) {
                    applyAlbumTags(tags, to: url)
                } else {
                    // Soon, not now: the rest of an album usually lands within the second.
                    library.rescanSoon()
                }
            }
            downloadEvents.send(update)

        case let .upload(update):
            let existing = uploads.firstIndex(where: { $0.id == update.id })
            if update.state == .transferring, let existing, uploads[existing].state == .transferring {
                pendingUploadProgress[update.id] = update
                scheduleProgressFlush()
                return
            }
            pendingUploadProgress[update.id] = nil
            let alreadyCompleted = existing.map { uploads[$0].state == .completed } ?? false
            if update.state == .completed, !alreadyCompleted {
                stats?.recordUpload(bytes: update.size, to: update.id.username)
            }
            if let existing {
                var item = uploads[existing]
                item.state = update.state
                item.sent = update.sent
                item.size = update.size
                uploads[existing] = item
            } else {
                uploads.insert(UploadItem(id: update.id, state: update.state, sent: update.sent, size: update.size), at: 0)
                if uploads.count > 100 { uploads.removeLast(uploads.count - 100) }
            }

        case let .listener(status):
            listenerStatus = status

        case let .log(line):
            appendLog(line)
        }
    }

    private func scheduleProgressFlush() {
        guard !progressFlushScheduled else { return }
        progressFlushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            self?.flushProgress()
        }
    }

    /// Applies the held-back byte counts with one change to each published list.
    private func flushProgress() {
        progressFlushScheduled = false
        if !pendingDownloadProgress.isEmpty {
            var updated = downloads
            var changed = false
            for index in updated.indices {
                guard let update = pendingDownloadProgress[updated[index].id],
                      updated[index].state == .transferring else { continue }
                updated[index].received = update.received
                updated[index].size = update.size
                changed = true
            }
            pendingDownloadProgress.removeAll()
            if changed { downloads = updated }
        }
        if !pendingUploadProgress.isEmpty {
            var updated = uploads
            var changed = false
            for index in updated.indices {
                guard let update = pendingUploadProgress[updated[index].id],
                      updated[index].state == .transferring else { continue }
                updated[index].sent = update.sent
                updated[index].size = update.size
                changed = true
            }
            pendingUploadProgress.removeAll()
            if changed { uploads = updated }
        }
    }

    private func appendLog(_ line: String) {
        let stamp = Formatting.time.string(from: Date())
        var lines = log.lines
        lines.append("\(stamp)  \(line)")
        if lines.count > 500 { lines.removeFirst(lines.count - 500) }
        log.lines = lines
        Diagnostics.shared.log(line, category: "soulseek")
    }
}
