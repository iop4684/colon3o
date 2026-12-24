import AVKit
import MediaPlayer
import SwiftUI

/// Full-screen player modelled on Apple Music: big artwork, or lyrics / queue with a compact
/// header, over a blurred copy of the artwork.
struct NowPlayingView: View {
    enum Mode {
        case artwork, lyrics, queue
    }

    @Environment(Player.self) private var player
    @EnvironmentObject private var favorites: FavoritesStore
    @Environment(LibraryStore.self) private var library
    @Environment(AppRouter.self) private var router
    /// For the Add to Playlist button's check (the song is in a playlist already).
    @EnvironmentObject private var playlists: PlaylistStore
    @State private var mode: Mode = .artwork
    @State private var showEqualizer = false
    /// The song whose lyrics timing is being adjusted (the small sheet over the lyrics).
    @State private var timingTrack: Track?
    /// Whether the song has a .lrc next to it, and whose; looked up when the song or its lyrics
    /// change rather than on every redraw.
    @State private var lyricsFile: PlayerMoreMenu.LyricsFile = .none
    /// Where the shown lyrics came from, from the lyrics view; shown under the scrub bar.
    @State private var lyricsCredit: LyricsCredit?
    @AppStorage(PerformanceTest.meterKey) private var showMeter = false
    @AppStorage(PerformanceTest.plainBackgroundKey) private var plainBackground = false
    /// How far the strip over the top of the lyrics or queue has been pulled down to close.
    @State private var pull: CGFloat = 0

    var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(.white.opacity(0.35))
                .frame(width: 60, height: 4)  // Apple Music's width
                .padding(.top, 10)
                .padding(.bottom, 14)

            if let track = player.current {
                switch mode {
                case .artwork:
                    largeArtwork
                    Spacer(minLength: 16)
                    titleRow(track, compact: false)
                        .padding(.bottom, 18)
                case .lyrics:
                    titleRow(track, compact: true)
                    ClockedLyrics(track: track, albumTitle: library.album(containing: track)?.title ?? track.album)
                        .padding(.horizontal, -28)
                        .overlay(alignment: .top) { pullStrip }
                        .onPreferenceChange(LyricsCreditKey.self) { lyricsCredit = $0 }
                        // A small button over the bottom right of the lyrics, its right edge lined up
                        // with the end of the scrub bar.
                        .overlay(alignment: .bottomTrailing) {
                            lyricsOptions(track)
                                .padding(.bottom, 10)
                        }
                case .queue:
                    titleRow(track, compact: true)
                    // Pulled down by its "Up Next" row: a strip over it covered the shuffle, repeat
                    // and Autoplay buttons, so they couldn't be tapped.
                    QueueView(pullToClose: pullGesture(minimumDistance: 8))
                        .padding(.horizontal, -28)
                }
                ScrubBar()
                    .padding(.top, mode == .artwork ? 0 : 8)
                    // In the gap under the times, without taking room: the buttons stay in the
                    // same place on every screen and don't move when the lyrics finish loading.
                    .overlay(alignment: .bottom) {
                        if mode == .lyrics, let lyricsCredit {
                            Text(lyricsCredit.text)
                                .font(.system(size: 9))
                                .foregroundStyle(.white.opacity(0.4))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .offset(y: 17)
                                .transition(.opacity)
                                .allowsHitTesting(false)
                        }
                    }
                transport
                    .padding(.vertical, 22)
                VolumeRow()
                bottomBar
                    .padding(.top, 22)
                    .padding(.bottom, 6)
            } else {
                Spacer()
                Text("Not Playing").font(.title2.weight(.semibold)).foregroundStyle(.white.opacity(0.7))
                Spacer()
            }
        }
        .padding(.horizontal, 28)
        .foregroundStyle(.white)
        // Follows the finger (less than one to one) while the strip over the lyrics is pulled.
        .offset(y: min(pull, 300) * 0.45)
        .onDisappear { pull = 0 }
        .background { PlayerBackground(image: plainBackground ? nil : player.artwork) }
        .overlay(alignment: .topLeading) {
            if showMeter { FrameMeterBadge().padding(.leading, 16).padding(.top, 2) }
        }
        .environment(\.colorScheme, .dark)
        // Pulling down to close is the system zoom transition's own gesture (set where the player
        // is presented): the player shrinks back into the mini player pill, like Apple Music. It
        // can't start on the lyrics or queue (they scroll), so a strip over their top also closes
        // the player when pulled (`pullStrip`).
        .sheet(isPresented: $showEqualizer) {
            NavigationStack { EqualizerView(equalizer: player.equalizer) }
                .presentationDetents([.medium, .large])
        }
        .sheet(item: $timingTrack) { track in
            // Small and see-through to the lyrics, so the change can be judged as the song plays.
            LyricsTimingSheet(track: track)
                .presentationDetents([.height(230)])
                .presentationBackgroundInteraction(.enabled(upThrough: .height(230)))
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.85), value: mode)
        .task(id: "\(player.current?.id ?? "")#\(router.lyricsRevision)#\(router.lyricsLoads)") {
            guard let track = player.current else { return }
            let file = LibraryStore.lyricsURL(for: track)
            lyricsFile = await Task.detached(priority: .utility) {
                !FileManager.default.fileExists(atPath: file.path) ? PlayerMoreMenu.LyricsFile.none
                    : (LyricsService.fetchedSource(of: file) == nil ? .yours : .fetched)
            }.value
        }
    }

    /// A strip over the top of the lyrics that closes the player when pulled down (the queue is
    /// pulled by its "Up Next" row instead, which has buttons a strip would cover). The
    /// system pull-down works on the header above but not on the lyrics or queue, which scroll,
    /// so with them open the area to grab was only the header; this makes it about 80 pt taller.
    /// (Scrolling and tapping the lyrics works everywhere below it.)
    private var pullStrip: some View {
        Color.clear
            .frame(height: 80)
            .contentShape(Rectangle())
            .gesture(pullGesture(minimumDistance: 0))
    }

    /// Pulling down far or fast enough closes the player; otherwise it springs back. With a
    /// minimum distance, taps still reach buttons under it.
    private func pullGesture(minimumDistance: CGFloat) -> AnyGesture<DragGesture.Value> {
        AnyGesture(
            DragGesture(minimumDistance: minimumDistance, coordinateSpace: .global)
                .onChanged { value in
                    let down = value.translation.height
                    guard pull > 0 || (down > 6 && down > abs(value.translation.width)) else { return }
                    pull = max(down, 0)
                }
                .onEnded { value in
                    if pull > 70 || (pull > 12 && value.predictedEndTranslation.height > 220) {
                        router.showPlayer = false
                    } else if pull > 0 {
                        withAnimation(.interpolatingSpring(stiffness: 260, damping: 26)) { pull = 0 }
                    }
                }
        )
    }

    /// The lyrics button: romaji and translation, and which source the lyrics and translation
    /// come from (picked by hand for this song, or automatic).
    private func lyricsOptions(_ track: Track) -> some View {
        let file = LibraryStore.lyricsURL(for: track)
        let credit = lyricsCredit
        return LyricsOptionsButton(
            trackID: track.id,
            isJapanese: !(credit?.japaneseLines.isEmpty ?? true),
            canPickLyrics: lyricsFile != .yours,
            lyricsSource: LyricsPreferences.shared.source(for: track.id),
            translationSource: LyricsPreferences.shared.translationSource(for: track.id),
            romajiSource: LyricsPreferences.shared.romajiSource(for: track.id),
            translationShown: credit?.translationSource,
            pickLyrics: { source in
                LyricsPreferences.shared.setSource(source, for: track.id)
                Task {
                    await LyricsService.shared.forget(cacheKey: track.id, fetchedFile: file)
                    router.lyricsChanged()
                }
            },
            pickTranslation: { source in
                LyricsPreferences.shared.setTranslationSource(source, for: track.id)
                router.lyricsChanged()
            },
            pickRomaji: { source in
                LyricsPreferences.shared.setRomajiSource(source, for: track.id)
                router.lyricsChanged()
            },
            findOnLyricsTranslate: {
                guard let lines = lyricsCredit?.japaneseLines, !lines.isEmpty else { return }
                router.findTranslation(for: track, lines: lines)
            },
            findRomajiOnLyricsTranslate: {
                guard let lines = lyricsCredit?.japaneseLines, !lines.isEmpty else { return }
                router.findTranslation(for: track, lines: lines, kind: .romaji)
            })
            .equatable()
    }

    private var largeArtwork: some View {
        // The square comes from Color.clear; the image sits in an overlay so an odd-shaped one
        // can never make the layout wider than the screen.
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image = player.artwork {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    ArtworkPlaceholder()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: player.isPlaying ? 24 : 10, y: 12)
            .scaleEffect(player.isPlaying ? 1 : 0.82)
            .animation(.spring(response: 0.45, dampingFraction: 0.7), value: player.isPlaying)
            .frame(maxHeight: .infinity)
            .transition(.scale(scale: 0.6).combined(with: .opacity))
    }

    @ViewBuilder
    private func titleRow(_ track: Track, compact: Bool) -> some View {
        HStack(spacing: 14) {
            if compact {
                ZStack {
                    if let image = player.artworkSmall ?? player.artwork {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        ArtworkPlaceholder()
                    }
                }
                .frame(width: 66, height: 66)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
                .onTapGesture { mode = .artwork }
            }
            ActionPopover(actions: libraryLinks(for: track)) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title)
                        .font(compact ? .headline : .title3.weight(.bold))
                        .lineLimit(1)
                    Text(track.artist)
                        .font(compact ? .subheadline : .title3)
                        .foregroundStyle(.white.opacity(0.6))
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
            }
            Spacer(minLength: 8)
            let inPlaylist = playlists.playlists.contains { $0.trackIDs.contains(track.id) }
            Button {
                router.addToPlaylist([track])
            } label: {
                Image(systemName: inPlaylist ? "text.badge.checkmark" : "text.badge.plus")
                    .font(.title3.weight(.semibold))
                    .frame(width: 34, height: 34)
                    .contentTransition(.symbolEffect(.replace))
            }
            .accessibilityLabel(inPlaylist ? "Add to Playlist (in a playlist already)" : "Add to Playlist")
            moreMenu(track)
        }
        .padding(.bottom, compact ? 12 : 0)
    }

    /// Tapping the song's name: its album and artist in the Library.
    private func libraryLinks(for track: Track) -> [PopoverAction] {
        var links: [PopoverAction] = []
        let album = library.album(containing: track)
        if let album {
            links.append(PopoverAction(title: "Go to Album", systemImage: "square.stack") { router.showInLibrary(album) })
        }
        if let artist = library.artist(named: track.artist) ?? album.flatMap({ library.artist(named: $0.artist) }) {
            links.append(PopoverAction(title: "Go to Artist", systemImage: "music.mic") { router.showInLibrary(artist) })
        }
        return links
    }

    /// The ••• menu, built from plain values so it only redraws when one of them changes. (It used
    /// to be rebuilt on every update of the player screen, which made an open menu flicker,
    /// worst over the lyrics.)
    private func moreMenu(_ track: Track) -> some View {
        let target = library.album(containing: track).map(ArtworkTarget.album) ?? .track(track)
        let file = LibraryStore.lyricsURL(for: track)
        return PlayerMoreMenu(
            trackID: track.id,
            artworkID: target.id,
            hasCustomArtwork: library.hasCustomArtwork(target),
            isFavorite: favorites.isFavorite(track),
            lyricsFile: lyricsFile,
            actions: PlayerMoreMenu.Actions(
                equalizer: { showEqualizer = true },
                toggleFavorite: { favorites.toggle(track) },
                findLyrics: {
                    mode = .lyrics
                    router.findLyrics(for: track)
                },
                findCover: { router.findCover(for: target) },
                searchAgain: {
                    mode = .lyrics
                    Task {
                        await LyricsService.shared.forget(cacheKey: track.id, fetchedFile: file)
                        router.lyricsChanged()
                    }
                },
                adjustTiming: {
                    mode = .lyrics
                    timingTrack = track
                },
                importLyrics: {
                    mode = .lyrics
                    router.importLyrics(for: track)
                },
                removeLyricsFile: {
                    Confirm.ask("Remove the lyrics file?", message: "The .lrc next to “\(track.title)” is deleted. Lyrics are looked up online again.",
                                button: "Remove") {
                        library.removeLyricsFile(for: track)
                        router.lyricsChanged()
                    }
                },
                artworkFromPhotos: { router.pickArtworkPhoto(for: target) },
                artworkFromFiles: { router.importArtworkFile(for: target) },
                removeArtwork: {
                    Confirm.ask("Use the original artwork?", message: "The picture you chose is removed.", button: "Use Original") {
                        Task { await library.removeCustomArtwork(for: target) }
                    }
                },
                shareURL: track.url))
            .equatable()
    }

    private var transport: some View {
        HStack {
            Spacer()
            Button { player.previous() } label: {
                Image(systemName: "backward.fill").font(.system(size: 32))
            }
            Spacer()
            Button { player.togglePlayPause() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 46))
                    .frame(width: 60, height: 60)
                    .contentTransition(.symbolEffect(.replace.downUp))
            }
            Spacer()
            Button { player.next() } label: {
                Image(systemName: "forward.fill").font(.system(size: 32))
            }
            Spacer()
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .light), trigger: player.isPlaying)
    }

    private var bottomBar: some View {
        HStack {
            modeButton(.lyrics, symbol: "quote.bubble")
            Spacer()
            AirPlayButton()
                .frame(width: 44, height: 44)
            Spacer()
            modeButton(.queue, symbol: "list.bullet")
        }
        .padding(.horizontal, 24)
    }

    private func modeButton(_ target: Mode, symbol: String) -> some View {
        Button {
            mode = mode == target ? .artwork : target
        } label: {
            Image(systemName: mode == target ? symbol + (symbol == "quote.bubble" ? ".fill" : "") : symbol)
                .font(.title3.weight(.semibold))
                .foregroundStyle(mode == target ? Color.black.opacity(0.75) : Color.white.opacity(0.7))
                .frame(width: 44, height: 44)
                .background(mode == target ? Color.white.opacity(0.8) : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
    }
}

/// Lyrics fed by the playback clock, so only this view redraws as the song plays.
struct ClockedLyrics: View {
    let track: Track
    let albumTitle: String?
    @Environment(Player.self) private var player
    @EnvironmentObject private var clock: PlaybackClock

    var body: some View {
        LyricsView(track: track, albumTitle: albumTitle, position: clock.position) { player.seek(to: $0) }
    }
}

/// Blurred, darkened artwork filling the screen.
struct PlayerBackground: View {
    let image: UIImage?

    /// The artwork blurred once, ahead of time. A live full-screen blur is redone by the GPU on
    /// every frame anything above it moves (the lyrics, all the time), which made the whole
    /// player stutter; a pre-blurred picture costs nothing to draw.
    @State private var blurred: UIImage?
    /// The last cover's blurred picture, so opening the player again has it from the first frame
    /// instead of fading it in while the player zooms open.
    @MainActor private static var last: (source: UIImage, blurred: UIImage)?

    init(image: UIImage?) {
        self.image = image
        if let image, let last = Self.last, last.source === image {
            _blurred = State(initialValue: last.blurred)
        }
    }

    /// The height of the status bar / Dynamic Island area. Pulled down, the sheet's top edge should
    /// be just where the finger has taken it, so the picture reaches up into that area as well
    /// (instead of starting below it and leaving a gap above the sheet the moment it moves).
    private static var topInset: CGFloat {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.safeAreaInsets.top ?? 0
    }

    var body: some View {
        let extra = Self.topInset
        GeometryReader { geometry in
            ZStack {
                Color(white: 0.18)
                if let blurred {
                    Image(uiImage: blurred)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height + extra)
                        .clipped()
                        .transition(.opacity)
                }
                // Darker than before, like Apple Music, so dimmed and lit lyrics stand apart.
                LinearGradient(colors: [.black.opacity(0.5), .black.opacity(0.6)], startPoint: .top, endPoint: .bottom)
            }
            .frame(width: geometry.size.width, height: geometry.size.height + extra)
            .drawingGroup()
            .offset(y: -extra)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.6), value: blurred)
        .task(id: image.map(ObjectIdentifier.init)) {
            let source = image
            if let source, let last = Self.last, last.source === source {
                if blurred !== last.blurred { blurred = last.blurred }
                return
            }
            let made = await Task.detached(priority: .userInitiated) { Self.blur(source) }.value
            guard !Task.isCancelled else { return }
            blurred = made
            if let source, let made { Self.last = (source, made) }
        }
    }

    /// Shrinks the artwork to a small thumbnail and blurs that: the same look as a radius-70 blur
    /// over the full-screen picture, for a fraction of the work, done once per song.
    nonisolated private static func blur(_ image: UIImage?) -> UIImage? {
        guard let image, image.size.width > 0, image.size.height > 0 else { return nil }
        let side: CGFloat = 96
        let scale = side / max(image.size.width, image.size.height)
        let size = CGSize(width: max(image.size.width * scale, 1), height: max(image.size.height * scale, 1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let input = small.cgImage,
              let blurred = SoftBlur.make(input, width: input.width, height: input.height, sigma: 7, saturation: 1.4)
        else { return small }
        return UIImage(cgImage: blurred)
    }
}

/// Thin progress bar that grows while dragging, with elapsed / remaining times and format badges.
struct ScrubBar: View {
    @Environment(Player.self) private var player
    @EnvironmentObject private var clock: PlaybackClock
    @State private var dragValue: Double?

    var body: some View {
        let duration = max(player.duration, 1)
        let value = dragValue ?? clock.position
        VStack(spacing: 6) {
            GeometryReader { geometry in
                let width = geometry.size.width
                let height: CGFloat = dragValue == nil ? 7 : 12
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule()
                        .fill(.white.opacity(dragValue == nil ? 0.75 : 0.95))
                        .frame(width: max(height, width * CGFloat(min(value / duration, 1))))
                }
                .frame(height: height)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let fraction = min(max(gesture.location.x / max(width, 1), 0), 1)
                            dragValue = Double(fraction) * duration
                        }
                        .onEnded { _ in
                            if let target = dragValue { player.seek(to: target) }
                            dragValue = nil
                        }
                )
                .animation(.spring(response: 0.3), value: dragValue == nil)
            }
            .frame(height: 20)

            HStack {
                Text(Formatting.duration(value))
                Spacer()
                badge
                Spacer()
                Text("-" + Formatting.duration(max(player.duration - value, 0)))
            }
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(0.55))
        }
    }

    @ViewBuilder
    private var badge: some View {
        if player.isSpatialPlayback {
            Label("Spatial", systemImage: "dot.radiowaves.left.and.right").font(.caption2.weight(.semibold))
        } else if player.bitPerfect, player.output.isBitPerfect(enabled: true) {
            Label("Bit-Perfect · \(Formatting.sampleRate(player.output.hardwareRate))", systemImage: "checkmark.seal.fill")
                .font(.caption2.weight(.semibold))
        } else if player.bitPerfect, let reason = player.output.blocker(enabled: true) {
            Label(reason, systemImage: "exclamationmark.triangle")
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        } else if let ext = player.current?.fileExtension, ["flac", "alac", "wav", "aif", "aiff"].contains(ext) {
            Label("Lossless", systemImage: "waveform").font(.caption2.weight(.semibold))
        } else if player.equalizer.isEnabled {
            Label("EQ", systemImage: "slider.vertical.3").font(.caption2.weight(.semibold))
        }
    }
}

struct VolumeRow: View {
    @StateObject private var volume = SystemVolume()
    @State private var dragging = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.fill").font(.footnote)
            // Drawn here like the scrub bar, so it always sits level with the icons (the system
            // slider re-laid itself out at times, off centre). The hidden system view behind it
            // sets the volume and keeps iOS's volume pop-up away while the player is open.
            GeometryReader { geometry in
                let width = geometry.size.width
                let height: CGFloat = dragging ? 12 : 7
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22))
                    Capsule()
                        .fill(.white.opacity(dragging ? 0.95 : 0.75))
                        .frame(width: max(height, width * CGFloat(volume.level)))
                }
                .frame(height: height)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            dragging = true
                            volume.set(Float(min(max(gesture.location.x / max(width, 1), 0), 1)))
                        }
                        .onEnded { _ in dragging = false }
                )
                .animation(.spring(response: 0.3), value: dragging)
            }
            .frame(height: 34)
            .background(alignment: .leading) {
                HiddenVolumeView(volume: volume).frame(width: 1, height: 1).opacity(0.01)
            }
            Image(systemName: "speaker.wave.3.fill").font(.footnote)
        }
        .foregroundStyle(.white.opacity(0.6))
    }
}

/// The system volume: followed through the audio session, and set through a hidden MPVolumeView
/// (the only way an app may change it).
@MainActor
final class SystemVolume: ObservableObject {
    @Published private(set) var level: Float = AVAudioSession.sharedInstance().outputVolume
    fileprivate weak var host: MPVolumeView?
    private var observation: NSKeyValueObservation?

    init() {
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] session, _ in
            let value = session.outputVolume
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.level = value } }
        }
    }

    func set(_ value: Float) {
        level = value
        // Looked up each time: MPVolumeView adds its slider after it's on screen.
        guard let slider = host?.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.value = value
        slider.sendActions(for: .valueChanged)
    }
}

private struct HiddenVolumeView: UIViewRepresentable {
    let volume: SystemVolume

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.isUserInteractionEnabled = false
        volume.host = view
        return view
    }

    func updateUIView(_ view: MPVolumeView, context: Context) {}
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = UIColor.white.withAlphaComponent(0.7)
        view.activeTintColor = .white
        view.prioritizesVideoDevices = false
        return view
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

struct QueueView: View {
    @Environment(Player.self) private var player
    @Environment(LibraryStore.self) private var library
    /// The suggestion whose Download button was tapped, waiting for confirmation.
    @State private var confirming: AutoplayItem?
    /// Closes the player when the "Up Next" row is pulled down.
    let pullToClose: AnyGesture<DragGesture.Value>

    init(pullToClose: AnyGesture<DragGesture.Value>) {
        self.pullToClose = pullToClose
    }

    private var showsAutoplay: Bool { player.autoplay && player.repeatMode == .off }

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Up Next").font(.headline)
                Spacer()
                toggle(symbol: "shuffle", active: player.shuffle) { player.toggleShuffle() }
                toggle(symbol: player.repeatMode == .one ? "repeat.1" : "repeat", active: player.repeatMode != .off) {
                    player.cycleRepeat()
                }
                toggle(symbol: "infinity", active: player.autoplay) { player.autoplay.toggle() }
                    .accessibilityLabel("Autoplay")
            }
            .padding(.horizontal, 28)
            // The whole row can be grabbed, under the buttons, so they still take taps.
            .contentShape(Rectangle())
            .gesture(pullToClose)

            if player.upNext.isEmpty, !showsAutoplay || player.autoplayUpcoming.isEmpty {
                Spacer()
                Group {
                    if player.repeatMode == .all {
                        Text("The queue will repeat.")
                    } else if showsAutoplay, player.isFindingAutoplay {
                        HStack(spacing: 8) {
                            ProgressView().tint(.white)
                            Text("Finding songs for Autoplay…")
                        }
                    } else if showsAutoplay, let note = player.autoplayNote {
                        Text(note).multilineTextAlignment(.center).padding(.horizontal, 28)
                    } else {
                        Text("Nothing else queued.")
                    }
                }
                .foregroundStyle(.white.opacity(0.6))
                Spacer()
            } else {
                List {
                    ForEach(Array(player.upNext.enumerated()), id: \.offset) { offset, track in
                        Button {
                            player.jump(to: player.index + 1 + offset)
                        } label: {
                            row(track)
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(.white.opacity(0.15))
                        .listRowInsets(EdgeInsets(top: 6, leading: 28, bottom: 6, trailing: 20))
                    }
                    .onMove { player.moveInQueue(from: $0, to: $1) }
                    .onDelete { player.removeFromQueue(at: $0) }

                    if showsAutoplay, !player.autoplayUpcoming.isEmpty {
                        Section {
                            ForEach(Array(player.autoplayUpcoming.enumerated()), id: \.element.id) { offset, item in
                                Group {
                                    if let track = item.track {
                                        Button {
                                            player.playAutoplay(at: offset)
                                        } label: {
                                            row(track, badge: item.isDiscovery ? "arrow.down.circle.fill" : nil).opacity(0.75)
                                        }
                                        .buttonStyle(.plain)
                                    } else {
                                        discoveryRow(item)
                                    }
                                }
                                .listRowBackground(Color.clear)
                                .listRowSeparatorTint(.white.opacity(0.15))
                                .listRowInsets(EdgeInsets(top: 6, leading: 28, bottom: 6, trailing: 20))
                            }
                            .onDelete { player.removeAutoplay(at: $0) }
                        } header: {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Image(systemName: "infinity")
                                    Text("Autoplay")
                                    Spacer()
                                    if player.isFindingAutoplay { ProgressView().controlSize(.small).tint(.white) }
                                }
                                .font(.subheadline.weight(.semibold))
                                if let note = player.autoplayNote {
                                    Text(note).font(.caption)
                                }
                            }
                            .foregroundStyle(.white.opacity(0.7))
                            .textCase(nil)
                            .padding(.leading, 12)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.editMode, .constant(.active))
                .confirmationDialog(confirming.map { "Download \u{201C}\($0.song.title)\u{201D}?" } ?? "",
                                    isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                                    titleVisibility: .visible, presenting: confirming) { item in
                    Button("Download") { player.confirmAutoplayDownload(item.id) }
                    Button("Cancel", role: .cancel) {}
                } message: { item in
                    Text("\(item.song.primaryArtist): found on Soulseek and saved to your library and the \u{201C}Found by Autoplay\u{201D} playlist. If it isn't ready when its turn comes, the next song plays and this one follows once it's done.")
                }
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.92),
                                             .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            }
        }
    }

    private func row(_ track: Track, badge: String? = nil) -> some View {
        HStack(spacing: 12) {
            ArtworkView(source: library.artwork(for: track), size: 48, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.title).lineLimit(1)
                HStack(spacing: 4) {
                    if let badge {
                        // Downloaded by autoplay from Soulseek.
                        Image(systemName: badge).font(.caption2)
                    }
                    Text(track.artist).lineLimit(1)
                }
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.6))
            }
            Spacer()
        }
    }

    /// A Last.fm pick that isn't in the library yet: shown while it's found and downloaded.
    private func discoveryRow(_ item: AutoplayItem) -> some View {
        HStack(spacing: 12) {
            ArtworkView(source: .remote(item.song.primaryArtist + " " + item.song.title), size: 48, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.song.title).lineLimit(1)
                Text(item.song.primaryArtist + " · " + discoveryStatus(item.state))
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.6))
                    .lineLimit(1)
            }
            .opacity(0.6)
            Spacer()
            switch item.state {
            case .offered:
                Button {
                    confirming = item
                } label: {
                    Image(systemName: "arrow.down.circle")
                        .font(.title2)
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Download \(item.song.title)")
            case .waiting, .searching, .downloading:
                // The percentage is in the line under the title.
                ProgressView()
                    .tint(.white)
                    .frame(width: 44, height: 44)
            case .ready:
                EmptyView()
            }
        }
    }

    private func discoveryStatus(_ state: AutoplayItem.State) -> String {
        switch state {
        case .ready: return "Ready"
        case .offered: return "Not downloaded"
        case .waiting: return "Waiting to download"
        case .searching: return "Searching Soulseek…"
        case let .downloading(fraction): return "Downloading \(Int(fraction * 100))%"
        }
    }

    private func toggle(symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(active ? Color.black.opacity(0.75) : Color.white.opacity(0.75))
                .frame(width: 38, height: 30)
                .background(active ? Color.white.opacity(0.8) : Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Draggable speed bar, 0.5× to 2×. Snaps to 0.5, 0.75, 1, 1.5 and 2 when you pass near them,
/// stops anywhere in between in 0.05 steps, and the preset labels underneath are tappable.
struct SpeedControl: View {
    @Environment(Player.self) private var player

    private let lower = Player.rateRange.lowerBound
    private let upper = Player.rateRange.upperBound

    static func label(_ rate: Float) -> String {
        var text = String(format: "%.2f", rate)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text + "×"
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack {
                Text("Speed").font(.caption.weight(.semibold))
                Spacer()
                Text(Self.label(player.playbackRate))
                    .font(.caption.weight(.bold).monospacedDigit())
                if abs(player.playbackRate - 1) >= 0.001 {
                    Button("Reset") { player.playbackRate = 1 }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .padding(.leading, 8)
                }
            }
            .foregroundStyle(.white.opacity(0.75))

            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.22)).frame(height: 6)
                    Capsule().fill(.white.opacity(0.8)).frame(width: max(6, position(player.playbackRate, width)), height: 6)
                    ForEach(Player.ratePresets, id: \.self) { preset in
                        Circle()
                            .fill(.white.opacity(0.55))
                            .frame(width: 4, height: 4)
                            .offset(x: position(preset, width) - 2)
                    }
                    Circle()
                        .fill(.white)
                        .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
                        .frame(width: 18, height: 18)
                        .offset(x: position(player.playbackRate, width) - 9)
                }
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { gesture in
                            let fraction = Float(min(max(gesture.location.x / width, 0), 1))
                            var value = lower + fraction * (upper - lower)
                            value = (value / 0.05).rounded() * 0.05
                            if let preset = Player.ratePresets.first(where: { abs($0 - value) <= 0.04 }) { value = preset }
                            if abs(value - player.playbackRate) > 0.001 { player.playbackRate = value }
                        }
                )
            }
            .frame(height: 26)

            GeometryReader { geometry in
                let width = max(geometry.size.width, 1)
                ForEach(Player.ratePresets, id: \.self) { preset in
                    Text(Self.label(preset))
                        .font(.caption2.weight(abs(preset - player.playbackRate) < 0.001 ? .bold : .regular).monospacedDigit())
                        .foregroundStyle(.white.opacity(abs(preset - player.playbackRate) < 0.001 ? 1 : 0.55))
                        .fixedSize()
                        .position(x: min(max(position(preset, width), 12), width - 12), y: 8)
                        .onTapGesture { player.playbackRate = preset }
                }
            }
            .frame(height: 16)
        }
        .sensoryFeedback(.selection, trigger: player.playbackRate) { _, new in
            Player.ratePresets.contains { abs($0 - new) < 0.001 }
        }
    }

    private func position(_ rate: Float, _ width: CGFloat) -> CGFloat {
        CGFloat((rate - lower) / (upper - lower)) * width
    }
}

/// The player's ••• menu. Equatable on the values it shows, so an open menu isn't rebuilt (and
/// doesn't flicker) every time the player screen updates during playback.
struct PlayerMoreMenu: View, Equatable {
    enum LyricsFile { case none, fetched, yours }

    struct Actions {
        let equalizer: () -> Void
        let toggleFavorite: () -> Void
        let findLyrics: () -> Void
        let findCover: () -> Void
        let searchAgain: () -> Void
        let adjustTiming: () -> Void
        let importLyrics: () -> Void
        let removeLyricsFile: () -> Void
        let artworkFromPhotos: () -> Void
        let artworkFromFiles: () -> Void
        let removeArtwork: () -> Void
        let shareURL: URL
    }

    let trackID: String
    let artworkID: String
    let hasCustomArtwork: Bool
    let isFavorite: Bool
    let lyricsFile: LyricsFile
    let actions: Actions

    @AppStorage(PerformanceTest.meterKey) private var showMeter = false
    @AppStorage(PerformanceTest.noSweepKey) private var noSweep = false
    @AppStorage(PerformanceTest.noFadeKey) private var noFade = false
    @AppStorage(PerformanceTest.plainBackgroundKey) private var plainBackground = false

    static func == (a: Self, b: Self) -> Bool {
        a.trackID == b.trackID && a.artworkID == b.artworkID && a.hasCustomArtwork == b.hasCustomArtwork
            && a.isFavorite == b.isFavorite
            && a.lyricsFile == b.lyricsFile
    }

    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .frame(width: 34, height: 34)
                .background(.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain)
        // A sheet of our own rather than a system menu (which was rebuilt, flickering and jumping
        // back to the top, whenever the player updated) or a popover (squeezed small under the
        // button, so its list barely scrolled). Half height, pull up for all of it.
        .sheet(isPresented: $shown) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    row("Equalizer", "slider.vertical.3", then: actions.equalizer)
                    row(isFavorite ? "Remove from Favorites" : "Favorite", isFavorite ? "star.slash" : "star", then: actions.toggleFavorite)
                    divider
                    row("Search Lyrics Again", "quote.bubble", then: actions.searchAgain)
                    row("Find Lyrics…", "magnifyingglass", then: actions.findLyrics)
                    row("Adjust Lyrics Timing…", "timer", then: actions.adjustTiming)
                    row("Import Lyrics (.lrc)…", "doc.text", then: actions.importLyrics)
                    if lyricsFile != .none {
                        row("Remove Lyrics File", "doc.badge.minus", role: .destructive, then: actions.removeLyricsFile)
                    }
                    divider
                    row("Find Cover Online…", "magnifyingglass", then: actions.findCover)
                    row("Artwork from Photos…", "photo.on.rectangle", then: actions.artworkFromPhotos)
                    row("Artwork from Files…", "folder", then: actions.artworkFromFiles)
                    if hasCustomArtwork {
                        row("Use Original Artwork", "arrow.uturn.backward", role: .destructive, then: actions.removeArtwork)
                    }
                    divider
                    ShareLink(item: actions.shareURL) {
                        Label("Share File", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    divider
                    DisclosureGroup {
                        Toggle("Show Frame Rate", isOn: $showMeter)
                        Toggle("Turn Off Word Sweep", isOn: $noSweep)
                        Toggle("Turn Off Edge Fade", isOn: $noFade)
                        Toggle("Plain Background", isOn: $plainBackground)
                    } label: {
                        Label("Performance Test", systemImage: "gauge.with.dots.needle.33percent")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                }
                .font(.body)
            }
            .padding(.top, 20)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private var divider: some View {
        Divider().padding(.vertical, 4)
    }

    /// Closes the popover first; what's chosen may open a sheet or a picker of its own.
    private func close(then action: @escaping () -> Void) {
        shown = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: action)
    }

    private func row(_ title: String, _ symbol: String, role: ButtonRole? = nil, then action: @escaping () -> Void) -> some View {
        Button(role: role) {
            close(then: action)
        } label: {
            Label(title, systemImage: symbol)
                .foregroundStyle(role == .destructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Moves a song's lyrics earlier or later, live, while it plays behind the sheet.
struct LyricsTimingSheet: View {
    let track: Track
    @ObservedObject private var preferences = LyricsPreferences.shared
    @Environment(\.dismiss) private var dismiss

    private var offset: Double { preferences.offset(for: track.id) }

    var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("Lyrics Timing").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.fontWeight(.semibold)
            }
            Text(summary)
                .font(.title3.monospacedDigit().weight(.semibold))
                .contentTransition(.numericText(value: offset))
                .animation(.snappy, value: offset)
            HStack(spacing: 10) {
                step(-0.5)
                step(-0.1)
                Button {
                    preferences.setOffset(0, for: track.id)
                } label: {
                    Image(systemName: "arrow.counterclockwise").frame(maxWidth: .infinity)
                }
                .disabled(offset == 0)
                step(0.1)
                step(0.5)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            Text("Lyrics behind the singing? Tap +. Ahead of it? Tap −. Saved for this song.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .sensoryFeedback(.selection, trigger: offset)
    }

    private var summary: String {
        if offset == 0 { return "Original timing" }
        return String(format: "%.1f s %@", abs(offset), offset > 0 ? "earlier" : "later")
    }

    private func step(_ amount: Double) -> some View {
        Button {
            preferences.setOffset(offset + amount, for: track.id)
        } label: {
            Text(String(format: "%+.1f", amount)).monospacedDigit().frame(maxWidth: .infinity)
        }
    }
}

/// A row of a source picker in the lyrics menu: Auto, a source, or opening LyricsTranslate to pick
/// there (never the current value, so choosing it always opens the site).
enum MenuPick<Source: Hashable>: Hashable {
    case auto
    case source(Source)
    case browse

    init(_ source: Source?) { self = source.map(MenuPick.source) ?? .auto }
}

/// The button over the bottom right of the lyrics: the source of the lyrics, translation and
/// romaji for this song, and romaji and translation on or off (at the bottom, nearest the button).
/// Equatable on what it shows, so an open menu isn't rebuilt while the song plays.
struct LyricsOptionsButton: View, Equatable {
    let trackID: String
    let isJapanese: Bool
    /// False when the lyrics are a .lrc you added (no source to pick).
    let canPickLyrics: Bool
    let lyricsSource: LyricsSource?
    let translationSource: TranslationSource?
    let romajiSource: RomajiSource?
    /// Where the translation shown came from, for the Auto entry.
    let translationShown: String?
    let pickLyrics: (LyricsSource?) -> Void
    let pickTranslation: (TranslationSource?) -> Void
    let pickRomaji: (RomajiSource?) -> Void
    let findOnLyricsTranslate: () -> Void
    let findRomajiOnLyricsTranslate: () -> Void

    @AppStorage(LyricsView.romajiKey) private var showRomaji = true
    @AppStorage(LyricsView.translationKey) private var showTranslation = true

    static func == (a: Self, b: Self) -> Bool {
        a.trackID == b.trackID && a.isJapanese == b.isJapanese && a.canPickLyrics == b.canPickLyrics
            && a.lyricsSource == b.lyricsSource && a.translationSource == b.translationSource
            && a.romajiSource == b.romajiSource && a.translationShown == b.translationShown
    }

    var body: some View {
        if isJapanese || canPickLyrics {
            Menu {
                // One row per source, showing the current choice; tapping it opens the choices.
                if canPickLyrics {
                    Picker(selection: Binding(get: { lyricsSource }, set: { pickLyrics($0) })) {
                        Text("Auto").tag(LyricsSource?.none)
                        ForEach(LyricsSource.allCases, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                    } label: {
                        Label("Lyrics", systemImage: "quote.bubble")
                    }
                    .pickerStyle(.menu)
                }
                if isJapanese {
                    // "LyricsTranslate…" has its own tag (`.browse`), so it opens the site even when
                    // LyricsTranslate is already the pick, to swap in another translation.
                    Picker(selection: Binding(get: { MenuPick(translationSource) }, set: { pick in
                        switch pick {
                        case .browse: findOnLyricsTranslate()
                        case let .source(source): if source != .lyricsTranslate { pickTranslation(source) }
                        case .auto: pickTranslation(nil)
                        }
                    })) {
                        Text("Auto" + (translationSource == nil ? (translationShown.map { " (\($0))" } ?? " (none found)") : ""))
                            .tag(MenuPick<TranslationSource>.auto)
                        Text("Musixmatch").tag(MenuPick.source(TranslationSource.musixmatch))
                        Text("UtaTime").tag(MenuPick.source(TranslationSource.utaTime))
                        if translationSource == .lyricsTranslate {
                            Text("LyricsTranslate").tag(MenuPick.source(TranslationSource.lyricsTranslate))
                        }
                        Label(translationSource == .lyricsTranslate ? "Pick Another on LyricsTranslate\u{2026}" : "LyricsTranslate\u{2026}",
                              systemImage: "globe").tag(MenuPick<TranslationSource>.browse)
                    } label: {
                        Label("Translation Source", systemImage: "translate")
                    }
                    .pickerStyle(.menu)
                    Picker(selection: Binding(get: { MenuPick(romajiSource) }, set: { pick in
                        switch pick {
                        case .browse: findRomajiOnLyricsTranslate()
                        case let .source(source): if source != .lyricsTranslate { pickRomaji(source) }
                        case .auto: pickRomaji(nil)
                        }
                    })) {
                        Text("Auto").tag(MenuPick<RomajiSource>.auto)
                        ForEach(RomajiSource.allCases.filter { $0 != .lyricsTranslate }, id: \.self) { Text($0.rawValue).tag(MenuPick.source($0)) }
                        if romajiSource == .lyricsTranslate {
                            Text("LyricsTranslate").tag(MenuPick.source(RomajiSource.lyricsTranslate))
                        }
                        Label(romajiSource == .lyricsTranslate ? "Pick Another on LyricsTranslate\u{2026}" : "LyricsTranslate\u{2026}",
                              systemImage: "globe").tag(MenuPick<RomajiSource>.browse)
                    } label: {
                        Label("Romaji Source", systemImage: "character.textbox")
                    }
                    .pickerStyle(.menu)
                    Section {
                        Toggle(isOn: $showRomaji) { Label("Romaji", systemImage: "character.textbox") }
                        Toggle(isOn: $showTranslation) { Label("Translation", systemImage: "translate") }
                    }
                }
            } label: {
                Image(systemName: "translate")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(showTranslation && isJapanese ? 0.85 : 0.18), in: Circle())
                    .foregroundStyle(showTranslation && isJapanese ? Color.black.opacity(0.75) : .white)
            }
            .menuOrder(.fixed)
        }
    }
}
