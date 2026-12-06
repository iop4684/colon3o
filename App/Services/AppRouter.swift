import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum AppTab: String, Hashable {
    case trending, library, search, downloads, settings
}

/// Whose cover a picked image replaces.
enum ArtworkTarget: Identifiable {
    case album(Album)
    case track(Track)
    case playlist(Playlist)

    var id: String { source.key }

    var source: ArtworkSource {
        switch self {
        case let .album(album): return .album(album)
        case let .track(track): return .track(track)
        case let .playlist(playlist): return .playlist(playlist.id)
        }
    }

    var title: String {
        switch self {
        case let .album(album): return album.title
        case let .track(track): return track.title
        case let .playlist(playlist): return playlist.name
        }
    }
}

/// What the shared file picker is choosing.
enum ImportKind {
    case music
    case playlist
    case lyrics(Track)
    case artwork(ArtworkTarget)
    case backup

    var types: [UTType] {
        switch self {
        case .music: return LibraryStore.importableTypes
        case .playlist: return [.m3uPlaylist, UTType(filenameExtension: "m3u8"), UTType(filenameExtension: "m3u")].compactMap { $0 }
        case .lyrics: return [UTType(filenameExtension: "lrc"), .plainText, .text].compactMap { $0 }
        case .artwork: return [.image]
        case .backup: return [.json]
        }
    }

    var allowsMultiple: Bool {
        if case .music = self { return true }
        return false
    }
}

/// Picking a translation on LyricsTranslate for a song; `lines` are its lyrics' lines, to match against.
struct TranslationSearchRequest: Identifiable {
    enum Kind { case translation, romaji }
    let id = UUID()
    let track: Track
    let lines: [String]
    var kind: Kind = .translation
}

/// "Find Lyrics…": search LRCLIB by hand for one song.
struct LyricsSearchRequest: Identifiable {
    let id = UUID()
    let track: Track
}

/// "Find Cover Online…" for an album or song.
struct CoverSearchRequest: Identifiable {
    let id = UUID()
    let target: ArtworkTarget
}

/// A backup to look at before restoring it.
struct BackupRestoreRequest: Identifiable {
    let id = UUID()
    let backup: BackupFile
    /// Where it came from, for the sheet ("Google Drive", or the file's name).
    let source: String
}

struct PlaylistRequest: Identifiable {
    let id = UUID()
    let tracks: [Track]
}

/// Merging albums or moving songs into one; both pick an album in a sheet.
struct AlbumRequest: Identifiable {
    enum Action {
        /// Pick another album to fold into this one.
        case merge(Album)
        /// Albums (and loose songs) selected together: pick the one the rest go into.
        case mergeSelected([Album], songs: [Track])
        case addSongs([Track])
    }

    let id = UUID()
    let action: Action
}

/// App-wide navigation and the pickers/sheets any screen can ask for (context menus can't
/// present things themselves). Also handles colon3:// links from the Dynamic Island,
/// Shortcuts and Back Tap.
@MainActor
final class AppRouter: ObservableObject {
    @Published var tab: AppTab {
        didSet { UserDefaults.standard.set(tab.rawValue, forKey: "selectedTab") }
    }
    @Published var showPlayer = false
    @Published var showWiFiTransfer = false
    @Published var playlistRequest: PlaylistRequest?
    @Published var showImporter = false
    @Published private(set) var importKind: ImportKind = .music
    @Published private(set) var photoTarget: ArtworkTarget?
    @Published var showPhotoPicker = false
    @Published var message: String?
    /// Bumped when local lyrics change so the lyrics view reloads.
    @Published private(set) var lyricsRevision = 0
    @Published var pendingSearch: String?
    /// The Spotify / Apple Music import sheet.
    @Published var playlistImport: ImportSheetRoute?
    /// The restore sheet.
    @Published var backupRestore: BackupRestoreRequest?
    /// Song Info, from a song's long-press menu.
    @Published var songInfo: Track?
    /// Edit Info, for a song or a whole album.
    @Published var tagEditing: TagEditTarget?
    /// Retag into Album / Add to Album.
    @Published var albumRequest: AlbumRequest?
    @Published var lyricsSearch: LyricsSearchRequest?
    @Published var translationSearch: TranslationSearchRequest?
    @Published var coverSearch: CoverSearchRequest?

    init() {
        // The Home tab is hidden in this fork; a saved Home selection opens Library instead.
        let saved = UserDefaults.standard.string(forKey: "selectedTab").flatMap(AppTab.init(rawValue:))
        tab = saved == .trending ? .library : (saved ?? .library)
    }

    func importMusic() { presentImporter(.music) }
    func importPlaylist() { presentImporter(.playlist) }
    func importLyrics(for track: Track) { presentImporter(.lyrics(track)) }
    func importArtworkFile(for target: ArtworkTarget) { presentImporter(.artwork(target)) }
    func importBackupFile() { presentImporter(.backup) }
    func findLyrics(for track: Track) { lyricsSearch = LyricsSearchRequest(track: track) }
    func findTranslation(for track: Track, lines: [String], kind: TranslationSearchRequest.Kind = .translation) {
        translationSearch = TranslationSearchRequest(track: track, lines: lines, kind: kind)
    }
    func findCover(for target: ArtworkTarget) { coverSearch = CoverSearchRequest(target: target) }
    func pickArtworkPhoto(for target: ArtworkTarget) {
        photoTarget = target
        showPhotoPicker = true
    }
    func addToPlaylist(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        playlistRequest = PlaylistRequest(tracks: tracks)
    }
    /// Opens the Search tab with "artist title" searched. Placeholder artists would only narrow
    /// the search to nothing, so those albums search by title alone.
    /// The Library tab's navigation, so other screens (the player) can open an album or artist there.
    @Published var libraryPath = NavigationPath()

    /// Closes the player and opens this album or artist in the Library tab.
    func showInLibrary<Value: Hashable>(_ value: Value) {
        showPlayer = false
        tab = .library
        var path = NavigationPath()
        path.append(value)
        libraryPath = path
    }

    func searchSoulseek(for album: Album) {
        let artist = ["Various Artists", "Unknown Artist"].contains(album.artist) ? "" : album.artist + " "
        pendingSearch = artist + album.title
        tab = .search
    }
    func mergeAlbum(_ album: Album) { albumRequest = AlbumRequest(action: .merge(album)) }
    func mergeAlbums(_ albums: [Album], songs: [Track]) {
        guard !albums.isEmpty else { return }
        albumRequest = AlbumRequest(action: .mergeSelected(albums, songs: songs))
    }
    func addToAlbum(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        albumRequest = AlbumRequest(action: .addSongs(tracks))
    }

    func lyricsChanged() { lyricsRevision += 1 }
    /// Bumped when the lyrics screen finishes loading (it may have saved a .lrc), so the player's
    /// menu looks at the song's lyrics file again.
    @Published private(set) var lyricsLoads = 0
    func lyricsLoaded() { lyricsLoads += 1 }

    func importPlaylist(from source: ImportSource) { playlistImport = .pick(source) }
    func showImportProgress() { playlistImport = .progress }

    private func presentImporter(_ kind: ImportKind) {
        importKind = kind
        showImporter = true
    }

    /// colon3://player, colon3://home (or trending), colon3://downloads, colon3://library, colon3://search?q=…, colon3://wifi
    func handle(_ url: URL) {
        switch url.host?.lowercased() {
        case "player", "nowplaying":
            showPlayer = true
        case "downloads", "transfers":
            showPlayer = false
            tab = .downloads
        case "library":
            showPlayer = false
            tab = .library
        case "home", "trending", "charts":
            showPlayer = false
            tab = .library  // Home tab hidden in this fork.
        case "search":
            showPlayer = false
            tab = .search
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "q" })?.value
            if let query, !query.isEmpty { pendingSearch = query }
        case "settings":
            showPlayer = false
            tab = .settings
        case "wifi", "transfer":
            showPlayer = false
            tab = .settings
            showWiFiTransfer = true
        default:
            break
        }
    }
}
