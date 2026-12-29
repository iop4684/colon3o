import Observation
import SwiftUI
import UIKit

/// The Library tab: the navigation around LibraryHome. Kept to just that, so opening an album or
/// going back doesn't redraw the library's four views underneath.
struct LibraryView: View {
    enum Scope: String, CaseIterable, Identifiable {
        case albums = "Albums", songs = "Songs", artists = "Artists", playlists = "Playlists"
        var id: String { rawValue }
    }

    enum Sort: String, CaseIterable, Identifiable {
        case title = "Title", artist = "Artist", recent = "Recently Added"
        case plays = "Most Played"
        var id: String { rawValue }
        /// Sorted by name, with letter sections and the A–Z index.
        var isAlphabetical: Bool { self == .title || self == .artist }
    }

    struct Section<Item>: Identifiable {
        let letter: String
        let items: [Item]
        var id: String { letter }
    }

    @Environment(AppRouter.self) private var router

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router.libraryPath) {
            LibraryHome()
                .navigationDestination(for: Album.self) { AlbumDetailView(album: $0) }
                .navigationDestination(for: ArtistEntry.self) { ArtistDetailView(artist: $0) }
                .navigationDestination(for: PlaylistRoute.self) { PlaylistDetailView(route: $0) }
        }
    }
}

extension LibraryView.Section: Sendable where Item: Sendable {}

/// What the library's four views show and which songs are selected. The views get this object and
/// each watches just the part it draws, so switching between them, selecting or a new sort in one
/// leaves the others alone.
@MainActor
@Observable
final class LibraryPages {
    typealias Scope = LibraryView.Scope
    typealias Sort = LibraryView.Sort
    typealias Section = LibraryView.Section

    /// Each view's sections, filtered and sorted once when something they depend on changes, away
    /// from the main thread. All of them are kept ready, so swiping to the next view has its page
    /// drawn already.
    private(set) var albums: [Section<LibraryItem>] = []
    private(set) var songs: [Section<Track>] = []
    @ObservationIgnored private(set) var songOrder: [Track] = []
    private(set) var artists: [Section<ArtistEntry>] = []

    var selecting = false
    var selection = Set<String>()
    var pendingDelete: [Track]?
    /// Where the switcher's highlight is drawn; it follows the view on screen with an animation.
    var highlighted: Scope?

    @ObservationIgnored private var build: Task<Void, Never>?

    /// Everything the sections are made from.
    struct Inputs: Sendable {
        var sort: Sort
        var query: String
        var favoritesOnly: Bool
        var items: [LibraryItem]
        var tracks: [Track]
        var artists: [ArtistEntry]
        var favoriteSongs: Set<String>
        var favoriteAlbums: Set<String>
        /// By song id; only filled in for Most Played.
        var plays: [String: Int]
    }

    /// Makes the sections again: the view on screen first, then the others.
    func refresh(_ inputs: Inputs, showing scope: Scope) {
        build?.cancel()
        build = Task {
            for page in [scope] + Scope.allCases.filter({ $0 != scope }) {
                switch page {
                case .albums:
                    let made = await Task.detached(priority: .userInitiated) { Self.albums(inputs) }.value
                    guard !Task.isCancelled else { return }
                    albums = made
                case .songs:
                    let made = await Task.detached(priority: .userInitiated) { () -> ([Section<Track>], [Track]) in
                        let sections = Self.songs(inputs)
                        return (sections, sections.flatMap(\.items))
                    }.value
                    guard !Task.isCancelled else { return }
                    songOrder = made.1
                    songs = made.0
                case .artists:
                    let made = await Task.detached(priority: .userInitiated) { Self.artists(inputs) }.value
                    guard !Task.isCancelled else { return }
                    artists = made
                case .playlists:
                    break
                }
            }
        }
    }

    func toggleSelection(_ id: String) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    func endSelection() {
        selection.removeAll()
        selecting = false
    }

    // MARK: Filtering and sections

    nonisolated private static func matches(_ query: String, _ text: String...) -> Bool {
        guard !query.isEmpty else { return true }
        return text.contains { $0.localizedCaseInsensitiveContains(query) }
    }

    nonisolated private static func albums(_ inputs: Inputs) -> [Section<LibraryItem>] {
        let query = inputs.query
        let items = inputs.items.filter { item in
            if inputs.favoritesOnly {
                let favorite: Bool
                switch item {
                case let .album(album):
                    favorite = inputs.favoriteAlbums.contains(album.id) || album.tracks.contains { inputs.favoriteSongs.contains($0.id) }
                case let .single(track):
                    favorite = inputs.favoriteSongs.contains(track.id)
                }
                if !favorite { return false }
            }
            switch item {
            case let .album(album):
                return matches(query, album.title, album.artist) || album.tracks.contains { matches(query, $0.title, $0.artist) }
            case let .single(track):
                return matches(query, track.title, track.artist)
            }
        }
        return sections(items, inputs, title: \.title, artist: \.artist, added: \.addedAt, songs: \.tracks)
    }

    nonisolated private static func songs(_ inputs: Inputs) -> [Section<Track>] {
        var favorites = Set<String>()
        if inputs.favoritesOnly {
            favorites = inputs.favoriteSongs
            for case let .album(album) in inputs.items where inputs.favoriteAlbums.contains(album.id) {
                favorites.formUnion(album.tracks.map(\.id))
            }
        }
        let tracks = inputs.tracks.filter { track in
            if inputs.favoritesOnly, !favorites.contains(track.id) { return false }
            return matches(inputs.query, track.title, track.artist, track.album ?? "")
        }
        return sections(tracks, inputs, title: \.title, artist: \.artist, added: \.addedAt, songs: { [$0] })
    }

    nonisolated private static func artists(_ inputs: Inputs) -> [Section<ArtistEntry>] {
        let query = inputs.query
        let artists = inputs.artists.filter { artist in
            matches(query, artist.name) || artist.albums.contains { matches(query, $0.title) }
                || artist.singles.contains { matches(query, $0.title) }
        }
        return sections(artists, inputs, title: \.name, artist: \.name,
                        added: { $0.albums.first?.addedAt ?? .distantPast },
                        songs: { $0.albums.flatMap(\.tracks) + $0.singles })
    }

    nonisolated private static func sections<Item>(_ items: [Item], _ inputs: Inputs, title: (Item) -> String,
                                                   artist: (Item) -> String, added: (Item) -> Date,
                                                   songs: (Item) -> [Track]) -> [Section<Item>] {
        switch inputs.sort {
        case .recent:
            return [Section(letter: "", items: items.sorted { added($0) > added($1) })]
        case .plays:
            // Highest first; an album or artist adds up its songs.
            let scored = items.map { item in
                (item: item, score: songs(item).reduce(0) { total, track in total + (inputs.plays[track.id] ?? 0) },
                 title: SortKey.Prepared(title(item)))
            }
            return [Section(letter: "", items: scored.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.title < rhs.title
            }.map(\.item))]
        case .title, .artist:
            // Each item's sort keys are worked out once, not again in every comparison.
            let byTitle = inputs.sort == .title
            let prepared = items.map { item in
                (item: item, key: SortKey.Prepared(byTitle ? title(item) : artist(item)), title: SortKey.Prepared(title(item)))
            }
            let sorted = prepared.sorted { lhs, rhs in
                if lhs.key.text != rhs.key.text { return lhs.key < rhs.key }
                return lhs.title < rhs.title
            }
            var result: [Section<Item>] = []
            var letter: String?
            var run: [Item] = []
            for entry in sorted {
                if entry.key.section != letter {
                    if let letter, !run.isEmpty { result.append(Section(letter: letter, items: run)) }
                    letter = entry.key.section
                    run = []
                }
                run.append(entry.item)
            }
            if let letter, !run.isEmpty { result.append(Section(letter: letter, items: run)) }
            return result
        }
    }
}

/// The library's title, search field, toolbar and its four views as pages.
private struct LibraryHome: View {
    typealias Scope = LibraryView.Scope
    typealias Sort = LibraryView.Sort

    @Environment(LibraryStore.self) private var library
    @EnvironmentObject private var favorites: FavoritesStore
    /// The player, reached without observing it.
    @Environment(\.playerActions) private var actions
    @Environment(AppRouter.self) private var router
    @Environment(StatsStore.self) private var stats

    @AppStorage("library.scope") private var scope: Scope = .albums
    @AppStorage("library.sort") private var sort: Sort = .title
    @State private var pages = LibraryPages()
    @State private var favoritesOnly = false
    @State private var query = ""
    @State private var confirmMerge = false

    /// What the sections depend on.
    private struct BuildKey: Equatable {
        var sort: Sort, query: String, favoritesOnly: Bool
        var scan: Int, favorites: Int, plays: Int
    }

    private var buildKey: BuildKey {
        BuildKey(sort: sort, query: query, favoritesOnly: favoritesOnly, scan: library.scanRevision,
                 favorites: favoritesOnly ? favorites.songs.hashValue ^ favorites.albums.hashValue : 0,
                 plays: sort == .plays ? stats.revision : 0)
    }

    private func refresh() {
        pages.refresh(LibraryPages.Inputs(
            sort: sort, query: query, favoritesOnly: favoritesOnly,
            items: library.items, tracks: library.tracks, artists: library.artists,
            favoriteSongs: favorites.songs, favoriteAlbums: favorites.albums,
            plays: sort == .plays ? stats.playCounts() : [:]), showing: scope)
    }

    var body: some View {
        content
            .onChange(of: buildKey, initial: true) { refresh() }
            .navigationTitle("Library")
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom) {
                if pages.selecting { selectionBar }
            }
            .confirmDelete($pages.pendingDelete) { _ in pages.endSelection() }
            .onAppear { if pages.highlighted == nil { pages.highlighted = scope } }
            .onChange(of: scope) { _, newScope in
                if !pages.selection.isEmpty { pages.selection.removeAll() }
                // Artists and playlists can't be selected, and have no Done button to leave with.
                if pages.selecting, newScope == .artists || newScope == .playlists { pages.endSelection() }
                withAnimation(.snappy(duration: 0.3)) { pages.highlighted = newScope }
            }
            .sensoryFeedback(.selection, trigger: scope)
            .confirmationDialog("Merge into which album?", isPresented: $confirmMerge, titleVisibility: .visible) {
                let chosen = selectedAlbums
                ForEach(Array(chosen.prefix(8))) { album in
                    Button(album.title) {
                        library.merge(chosen, into: album)
                        pages.endSelection()
                    }
                }
            } message: {
                Text("The other albums' songs join the one you pick, which keeps its name and cover. No files are changed, and the album's menu can separate them again.")
            }
    }

    @ViewBuilder
    private var content: some View {
        if library.tracks.isEmpty {
            ScrollView {
                LibraryScopeSwitcher(pages: pages)
                EmptyStateView(title: library.isScanning ? "Loading Library…" : "No Music Yet",
                               message: "Download from Search, tap + to import files, or copy music into colon3 › Music in the Files app.",
                               systemImage: "music.note.house")
                    .padding(.top, 60)
                if !library.isScanning {
                    Button("Import Music") { router.importMusic() }
                        .buttonStyle(.borderedProminent)
                }
            }
        } else {
            VStack(spacing: 0) {
                // A search field of the view's own, always under the title. The system search bar
                // stayed hidden with the views as pages, and shown always it took the title away when
                // tapped and didn't bring it back (the navigation bar can't follow a page's scrolling).
                LibrarySearchField(text: $query)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
                // The views sit side by side as pages: drag sideways from anywhere and the page follows
                // your finger, like swiping between apps; the switcher still jumps straight to one.
                TabView(selection: $scope) {
                    ForEach(Scope.allCases) { page in
                        Group {
                            switch page {
                            case .albums: LibraryAlbumsPage(pages: pages, searching: !query.isEmpty)
                            case .songs: LibrarySongsPage(pages: pages, searching: !query.isEmpty)
                            case .artists: LibraryArtistsPage(pages: pages, searching: !query.isEmpty)
                            case .playlists: LibraryPlaylistsPage(pages: pages, query: query)
                            }
                        }
                        .tag(page)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .scrollDismissesKeyboard(.immediately)
            }
        }
    }

    /// Looks like the system search bar: a magnifying glass, a clear button once something's
    /// typed, and Cancel while typing (clears the search and puts the keyboard away).
    private struct LibrarySearchField: View {
        @Binding var text: String
        @FocusState private var focused: Bool

        var body: some View {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Search your library", text: $text)
                        .focused($focused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    if !text.isEmpty {
                        Button { text = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear")
                    }
                }
                .padding(.horizontal, 8)
                .frame(height: 36)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { focused = true }
                if focused {
                    Button("Cancel") {
                        text = ""
                        focused = false
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.25), value: focused)
        }
    }

    // MARK: Selection

    /// The selected albums and loose songs that the current search and filter still show.
    private var selectedItems: [LibraryItem] {
        guard scope == .albums, !pages.selection.isEmpty else { return [] }
        let visible = Set(pages.albums.flatMap { $0.items.map(\.id) }).intersection(pages.selection)
        return library.items.filter { visible.contains($0.id) }
    }

    private var selectedTracks: [Track] {
        switch scope {
        case .albums:
            return selectedItems.flatMap(\.tracks)
        case .songs:
            guard !pages.selection.isEmpty else { return [] }
            let visible = Set(pages.songOrder.map { "t:" + $0.id }).intersection(pages.selection)
            return library.tracks.filter { visible.contains("t:" + $0.id) }
        case .artists, .playlists:
            return []
        }
    }

    private var selectedAlbums: [Album] {
        selectedItems.compactMap { if case let .album(album) = $0 { return album } else { return nil } }
    }

    private var selectedSingles: [Track] {
        selectedItems.compactMap { if case let .single(track) = $0 { return track } else { return nil } }
    }

    private var selectionBar: some View {
        let tracks = selectedTracks
        let albumCount = selectedAlbums.count
        return HStack {
            Button { actions.player?.play(tracks); pages.endSelection() } label: { Label("Play", systemImage: "play.fill") }
            Spacer()
            Button { actions.player?.playNext(tracks); pages.endSelection() } label: { Label("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") }
            Spacer()
            Button { toggleFavorites(); pages.endSelection() } label: { Label("Favorite", systemImage: "star") }
            Spacer()
            Button { router.addToPlaylist(tracks); pages.endSelection() } label: { Label("Add to Playlist", systemImage: "text.badge.plus") }
            Spacer()
            if scope == .albums {
                let albums = selectedAlbums, singles = selectedSingles
                // Two ways to merge: Merge Albums only groups them in the app (undoable, files
                // untouched); Retag into Album writes the chosen album's tags into the files.
                Menu {
                    Button { confirmMerge = true } label: {
                        Label("Merge Albums", systemImage: "square.stack")
                            .labelStyle(.titleAndIcon)
                    }
                    .disabled(albumCount < 2)
                    Button { router.mergeAlbums(albums, songs: singles); pages.endSelection() } label: {
                        Label("Retag into Album\u{2026}", systemImage: "tag")
                            .labelStyle(.titleAndIcon)
                    }
                    .disabled(albums.isEmpty || albums.count + singles.count < 2)
                } label: {
                    Label("Merge", systemImage: "arrow.triangle.merge")
                }
                .disabled(albums.isEmpty || albums.count + singles.count < 2)
            } else {
                Button { router.addToAlbum(tracks); pages.endSelection() } label: {
                    Label("Add to Album", systemImage: "rectangle.stack.badge.plus")
                }
            }
            Spacer()
            Button(role: .destructive) { pages.pendingDelete = tracks } label: { Label("Delete", systemImage: "trash") }
        }
        .labelStyle(.iconOnly)
        .font(.title3)
        .disabled(tracks.isEmpty)
        .padding(.horizontal, 28)
        .padding(.vertical, 14)
        .background(.bar)
    }

    private func toggleFavorites() {
        switch scope {
        case .albums:
            let items = selectedItems
            let allFavorite = items.allSatisfy { favorites.isFavorite($0) }
            favorites.set(items, favorite: !allFavorite)
        case .songs:
            let tracks = selectedTracks
            let allFavorite = tracks.allSatisfy { favorites.isFavorite($0) }
            for track in tracks { favorites.set(track, favorite: !allFavorite) }
        case .artists, .playlists:
            break
        }
    }

    // MARK: Toolbar

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if scope == .albums || scope == .songs {
                Button(pages.selecting ? "Done" : "Select") {
                    if pages.selecting { pages.endSelection() } else { pages.selecting = true }
                }
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Toggle(isOn: $favoritesOnly) {
                    Label("Favorites Only", systemImage: "star")
                }
                Picker("Sort By", selection: $sort) {
                    ForEach(Sort.allCases) { Text($0.rawValue).tag($0) }
                }
            } label: {
                Image(systemName: favoritesOnly ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
            }
            Menu {
                Button {
                    router.importMusic()
                } label: {
                    Label("Import Files or Folders…", systemImage: "square.and.arrow.down")
                }
                Button {
                    router.importPlaylist()
                } label: {
                    Label("Import Playlist (.m3u)…", systemImage: "music.note.list")
                }
                Button {
                    router.importPlaylist(from: .spotify)
                } label: {
                    Label("Import from Spotify…", systemImage: ImportSource.spotify.systemImage)
                }
                Button {
                    router.importPlaylist(from: .appleMusic)
                } label: {
                    Label("Import from Apple Music…", systemImage: ImportSource.appleMusic.systemImage)
                }
                Button {
                    router.importPlaylist(from: .youTubeMusic)
                } label: {
                    Label("Import from YouTube Music…", systemImage: ImportSource.youTubeMusic.systemImage)
                }
                Button {
                    router.tab = .settings
                    router.showWiFiTransfer = true
                } label: {
                    Label("Wi-Fi Transfer", systemImage: "wifi")
                }
                Button {
                    library.rescan()
                } label: {
                    Label("Rescan Library", systemImage: "arrow.clockwise")
                }
            } label: {
                LibraryImportIcon()
            }
        }
    }
}

/// The + button's picture, a spinner while songs are imported or looked for. On its own, so a scan
/// (each time the app opens) redraws just this.
private struct LibraryImportIcon: View {
    @Environment(LibraryStore.self) private var library

    var body: some View {
        if library.isImporting || library.isScanning {
            ProgressView()
        } else {
            Image(systemName: "plus")
        }
    }
}

// MARK: - Parts the pages share

/// A segmented control drawn here rather than the system one. Every page carries its own copy, and
/// they all draw the highlight from `pages.highlighted`, so it slides across whichever is on screen.
private struct LibraryScopeSwitcher: View {
    let pages: LibraryPages
    @AppStorage("library.scope") private var selection: LibraryView.Scope = .albums

    var body: some View {
        let all = LibraryView.Scope.allCases
        let highlighted = pages.highlighted ?? selection
        GeometryReader { geo in
            let width = geo.size.width / CGFloat(all.count)
            let index = CGFloat(all.firstIndex(of: highlighted) ?? 0)
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.tertiarySystemFill))
                Capsule()
                    .fill(Color(.systemGray3))
                    .frame(width: width - 4, height: geo.size.height - 4)
                    .offset(x: index * width + 2)
                HStack(spacing: 0) {
                    ForEach(all) { scope in
                        Button { selection = scope } label: {
                            Text(scope.rawValue)
                                .font(.subheadline.weight(scope == highlighted ? .semibold : .regular))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(scope == selection ? .isSelected : [])
                    }
                }
            }
        }
        .frame(height: 32)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }
}

private struct LibrarySectionHeader: View {
    let letter: String

    var body: some View {
        Text(letter)
            .font(.title3.weight(.bold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
    }
}

/// The A–Z index over a page's right edge.
private struct LibraryLetterIndex: ViewModifier {
    let letters: [String]
    let shown: Bool
    let proxy: ScrollViewProxy

    func body(content: Content) -> some View {
        content.overlay(alignment: .trailing) {
            if shown, letters.count > 1 {
                SectionIndexBar(available: letters) { letter in
                    proxy.scrollTo("section-" + letter, anchor: .top)
                }
                .padding(.trailing, 2)
            }
        }
    }
}

// MARK: - Albums

private struct LibraryAlbumsPage: View {
    let pages: LibraryPages
    let searching: Bool
    @AppStorage("library.sort") private var sort: LibraryView.Sort = .title

    private static let columns = [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]

    var body: some View {
        let sections = pages.albums
        let letters = sections.map(\.letter).filter { !$0.isEmpty }
        ScrollViewReader { proxy in
            ScrollView {
                LibraryScopeSwitcher(pages: pages)
                LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 20) {
                    ForEach(sections) { section in
                        Section {
                            ForEach(section.items) { item in LibraryTile(item: item, pages: pages) }
                        } header: {
                            if !section.letter.isEmpty {
                                LibrarySectionHeader(letter: section.letter).id("section-" + section.letter)
                            }
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .modifier(LibraryLetterIndex(letters: letters, shown: sort.isAlphabetical && !searching, proxy: proxy))
        }
    }
}

/// An album or loose song in the grid.
private struct LibraryTile: View {
    let item: LibraryItem
    let pages: LibraryPages

    @Environment(LibraryStore.self) private var library
    @EnvironmentObject private var favorites: FavoritesStore
    @Environment(\.playerActions) private var actions

    /// As it is in the library now (items count as equal when their id is, so an edited one
    /// wouldn't reach this view otherwise).
    private var current: LibraryItem {
        switch item {
        case let .album(album): return library.album(id: album.id).map(LibraryItem.album) ?? item
        case let .single(track): return library.track(id: track.id).map(LibraryItem.single) ?? item
        }
    }

    var body: some View {
        let item = current
        let selecting = pages.selecting
        let isSelected = selecting && pages.selection.contains(item.id)
        let label = VStack(alignment: .leading, spacing: 3) {
            ArtworkView(source: item.artwork, cornerRadius: 8)
                .overlay(alignment: .bottomTrailing) {
                    if selecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .font(.title2)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, isSelected ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.black.opacity(0.3)))
                            .padding(6)
                    }
                }
            HStack(spacing: 4) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                if favorites.isFavorite(item) {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.tint)
                }
            }
            Text(subtitle(item))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())

        Group {
            if selecting {
                Button { pages.toggleSelection(item.id) } label: { label }
            } else {
                switch item {
                case let .album(album):
                    NavigationLink(value: album) { label }
                case let .single(track):
                    Button { actions.player?.play([track]) } label: { label }
                }
            }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                actions.player?.play(item.tracks)
            } label: {
                Label("Play", systemImage: "play")
            }
            Button {
                actions.player?.play(item.tracks, shuffled: true)
            } label: {
                Label("Shuffle", systemImage: "shuffle")
            }
            if case let .album(album) = item {
                TrackMenuItems(tracks: album.tracks, album: album) { pages.pendingDelete = $0 }
            } else {
                TrackMenuItems(tracks: item.tracks) { pages.pendingDelete = $0 }
            }
        }
    }

    private func subtitle(_ item: LibraryItem) -> String {
        switch item {
        case let .album(album): return album.artist
        case let .single(track): return "\(track.artist) · Song"
        }
    }
}

// MARK: - Songs

private struct LibrarySongsPage: View {
    let pages: LibraryPages
    let searching: Bool
    @Environment(\.playerActions) private var actions
    @AppStorage("library.sort") private var sort: LibraryView.Sort = .title

    var body: some View {
        let sections = pages.songs
        let letters = sections.map(\.letter).filter { !$0.isEmpty }
        ScrollViewReader { proxy in
            ScrollView {
                LibraryScopeSwitcher(pages: pages)
                HStack(spacing: 12) {
                    Button { actions.player?.play(pages.songOrder) } label: {
                        Label("Play", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    Button { actions.player?.play(pages.songOrder, shuffled: true) } label: {
                        Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
                .disabled(sections.isEmpty)

                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: []) {
                    ForEach(sections) { section in
                        if !section.letter.isEmpty {
                            LibrarySectionHeader(letter: section.letter)
                                .id("section-" + section.letter)
                                .padding(.horizontal, 20)
                        }
                        ForEach(section.items) { track in
                            LibrarySongRow(track: track, showsPlays: sort == .plays, pages: pages)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .modifier(LibraryLetterIndex(letters: letters, shown: sort.isAlphabetical && !searching, proxy: proxy))
        }
    }
}

private struct LibrarySongRow: View {
    let track: Track
    /// The play count instead of the album (sorted by Most Played).
    let showsPlays: Bool
    let pages: LibraryPages

    @Environment(LibraryStore.self) private var library
    @Environment(StatsStore.self) private var stats
    @Environment(\.playerActions) private var actions

    /// Artist and album, plus the number the list is sorted by.
    private var subtitle: String {
        var parts = [(library.track(id: track.id) ?? track).artist]
        if showsPlays {
            let plays = stats.plays(of: track)
            parts.append("\(plays) play\(plays == 1 ? "" : "s")")
        } else if let album = library.album(containing: track)?.title {
            parts.append(album)
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let id = "t:" + track.id
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if pages.selecting {
                    pages.toggleSelection(id)
                } else if let index = pages.songOrder.firstIndex(of: track) {
                    actions.player?.play(pages.songOrder, startAt: index)
                }
            } label: {
                TrackRow(track: track, subtitle: subtitle,
                         isSelected: pages.selecting ? pages.selection.contains(id) : nil)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.plain)
            .liftedRowBackground()
            .contextMenu {
                TrackMenuItems(tracks: [library.track(id: track.id) ?? track]) { pages.pendingDelete = $0 }
            }
            Divider().padding(.leading, 80)
        }
    }
}

// MARK: - Artists

private struct LibraryArtistsPage: View {
    let pages: LibraryPages
    let searching: Bool

    var body: some View {
        let grouped = pages.artists
        let letters = grouped.map(\.letter).filter { !$0.isEmpty }
        ScrollViewReader { proxy in
            ScrollView {
                LibraryScopeSwitcher(pages: pages)
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(grouped) { section in
                        if !section.letter.isEmpty {
                            LibrarySectionHeader(letter: section.letter)
                                .id("section-" + section.letter)
                                .padding(.horizontal, 20)
                        }
                        ForEach(section.items) { artist in
                            NavigationLink(value: artist) {
                                HStack(spacing: 14) {
                                    ArtworkView(source: artist.artwork, size: 56, cornerRadius: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(artist.name).lineLimit(1)
                                        Text("\(artist.trackCount) song\(artist.trackCount == 1 ? "" : "s")")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Divider().padding(.leading, 90)
                        }
                    }
                }
                .padding(.bottom, 24)
            }
            .modifier(LibraryLetterIndex(letters: letters, shown: !searching, proxy: proxy))
        }
    }
}

// MARK: - Playlists

private struct LibraryPlaylistsPage: View {
    let pages: LibraryPages
    let query: String

    var body: some View {
        ScrollView {
            LibraryScopeSwitcher(pages: pages)
            PlaylistsListContent(query: query)
        }
    }
}
