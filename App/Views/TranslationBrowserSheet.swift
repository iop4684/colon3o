import Combine
import SwiftUI
import WebKit

/// LyricsTranslate (lyricstranslate.com), opened by you in a browser inside the app: it starts on
/// the site's search for the song, you open the translation you want, and Use This reads that one
/// page and matches its lines to the song's lyrics. The site has no API and only lets real
/// browsers in, so nothing is ever loaded from it in the background.
enum LyricsTranslate {
    static let name = "LyricsTranslate"

    static func searchURL(title: String, artist: String) -> URL {
        var components = URLComponents(string: "https://lyricstranslate.com/en/site-search")!
        components.queryItems = [URLQueryItem(name: "query", value: "\(artist) \(title)")]
        return components.url!
    }

    /// What Use This reads off the page shown.
    struct Page: Decodable {
        var japanese: [String] = []
        /// The translated line for each Japanese line ("" when it has none).
        var translation: [String] = []
        /// Whether the page's other side is romaji: its title, heading or address says
        /// transliteration, romanization or romaji (the site uses all three).
        var romanized = false
        var error: String?
    }

    /// A translation page shows the original in #original-lyrics and the translation in
    /// #translation-body. A song's own page shows the original in #song-body, and its
    /// "transliteration" button (then Transliteration) fills #song-transliteration in place, without
    /// leaving the page. Either way each line is labelled ll-<verse>-<line> on both sides.
    static let readScript = """
    (() => {
      const label = e => ((e.getAttribute('class') || '').match(/\\bll-\\d+-\\d+\\b/) || [])[0];
      const lines = e => e ? [...e.querySelectorAll('[class*="ll-"]')].filter(label) : [];
      let original = document.querySelector('#original-lyrics');
      let translated = document.querySelector('#translation-body');
      let inline = false;
      if (!original || !translated) {
        const romaji = document.querySelector('#song-transliteration');
        if (lines(romaji).length) {
          original = document.querySelector('#song-body');
          translated = romaji;
          inline = true;
        }
      }
      if (!original || !translated) {
        const onSongPage = !!document.querySelector('#song-body');
        return JSON.stringify({japanese: [], translation: [], romanized: false,
                               error: onSongPage ? 'songPage' : 'notTranslation'});
      }
      const byLabel = {};
      lines(translated).forEach(e => { byLabel[label(e)] = e.innerText.trim(); });
      const japanese = [], translation = [];
      lines(original).forEach(e => { japanese.push(e.innerText.trim()); translation.push(byLabel[label(e)] || ''); });
      const heading = (document.querySelector('h1') || {}).textContent || '';
      const romanized = inline || /translit|romaniz|romaji/i.test(document.title + ' ' + heading + ' ' + location.pathname);
      return JSON.stringify({japanese, translation, romanized});
    })()
    """
}

struct TranslationBrowserSheet: View {
    let request: TranslationSearchRequest

    @EnvironmentObject private var router: AppRouter
    @Environment(\.dismiss) private var dismiss
    @StateObject private var browser = Browser()
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            BrowserView(webView: browser.webView)
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .top) {
                    if browser.isLoading { ProgressView().padding(.top, 8) }
                }
                .navigationTitle(LyricsTranslate.name)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        if working {
                            ProgressView()
                        } else {
                            Button("Use This") { Task { await use() } }
                                .disabled(browser.isLoading)
                        }
                    }
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button { browser.webView.goBack() } label: { Image(systemName: "chevron.backward") }
                            .disabled(!browser.canGoBack)
                        Button { browser.webView.goForward() } label: { Image(systemName: "chevron.forward") }
                            .disabled(!browser.canGoForward)
                        Spacer()
                        Text(request.kind == .romaji ? "Open the transliteration, then tap Use This"
                                                     : "Open a translation, then tap Use This")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button { browser.webView.reload() } label: { Image(systemName: "arrow.clockwise") }
                    }
                }
                .alert("Couldn't use this page", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(problem ?? "")
                }
        }
        .onAppear {
            if browser.webView.url == nil {
                browser.webView.load(URLRequest(url: LyricsTranslate.searchURL(title: request.track.title,
                                                                              artist: request.track.artist)))
            }
        }
    }

    /// The transliteration on the page shown, kept as the song's romaji if it fits its lyrics.
    private func useRomaji(_ page: LyricsTranslate.Page) async {
        let lines = request.lines
        let result = await Task.detached(priority: .userInitiated) {
            UtaTime.lineUp(japanese: page.japanese, romaji: page.translation, to: lines)
        }.value
        let share = result.total == 0 ? 0 : Double(result.matched) / Double(result.total)
        Diagnostics.shared.log("Lyrics: LyricsTranslate transliteration \(browser.webView.url?.path ?? "?"): "
                               + "\(result.matched) of \(result.total) song lines match", category: "lyrics")
        guard share >= 0.5, !result.romaji.isEmpty else {
            problem = "Only \(result.matched) of \(result.total) lines match this song's lyrics, so it may be another song or version."
            return
        }
        await LyricsService.shared.saveRomaji(result.romaji, cacheKey: request.track.id)
        LyricsPreferences.shared.setRomajiSource(.lyricsTranslate, for: request.track.id)
        router.lyricsChanged()
        dismiss()
    }

    /// Reads the translation on the page shown and keeps it for the song if it fits its lyrics.
    private func use() async {
        working = true
        defer { working = false }
        let json = (try? await browser.webView.evaluateJavaScript(LyricsTranslate.readScript)) as? String
        guard let data = json?.data(using: .utf8), let page = try? JSONDecoder().decode(LyricsTranslate.Page.self, from: data) else {
            problem = "The page couldn't be read."
            return
        }
        guard page.error == nil, !page.japanese.isEmpty else {
            if page.error == "songPage" {
                problem = request.kind == .romaji
                    ? "Tap \"transliteration\" next to the song's title and choose Transliteration, so the romaji shows beside the lyrics, then tap Use This."
                    : "Open one of the song's translations from the list on this page, then tap Use This."
                return
            }
            problem = request.kind == .romaji
                ? "Open the song's transliteration first: the page with the lyrics and the romaji side by side."
                : "Open one of the song's translations first: the page with the lyrics and the translation side by side."
            return
        }
        let isTransliteration = page.romanized
        if request.kind == .romaji {
            guard isTransliteration else {
                problem = "This is a translation. For romaji, open the song's romanization or transliteration."
                return
            }
            await useRomaji(page)
            return
        }
        guard !isTransliteration else {
            problem = "This is a transliteration (romaji). Pick it from the Romaji source instead, or open a translation here."
            return
        }
        // Off the main thread: matching every line against the page's text can take a moment on long songs.
        let lines = request.lines
        let result = await Task.detached(priority: .userInitiated) {
            UtaTime.lineUp(japanese: page.japanese, translation: page.translation, to: lines)
        }.value
        let share = result.total == 0 ? 0 : Double(result.matched) / Double(result.total)
        Diagnostics.shared.log("Lyrics: LyricsTranslate page \(browser.webView.url?.path ?? "?"): \(page.japanese.count) lines, "
                               + "\(result.matched) of \(result.total) song lines match, \(result.translation.count) translated",
                               category: "lyrics")
        guard share >= 0.5, !result.translation.isEmpty else {
            problem = "Only \(result.matched) of \(result.total) lines match this song's lyrics, so it may be another song or version."
            return
        }
        await LyricsService.shared.saveTranslation(
            ManualTranslation(translation: result.translation, continues: result.continues, source: LyricsTranslate.name,
                              japanese: page.japanese, translated: page.translation),
            cacheKey: request.track.id)
        LyricsPreferences.shared.setTranslationSource(.lyricsTranslate, for: request.track.id)
        router.lyricsChanged()
        dismiss()
    }
}

/// The page shown, and whether it can go back or forward. Uses the default website data store, so
/// the site's cookies are kept between visits like in Safari.
@MainActor
private final class Browser: ObservableObject {
    let webView: WKWebView
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    private var watchers: Set<AnyCancellable> = []

    init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.publisher(for: \.canGoBack).receive(on: RunLoop.main).sink { [weak self] in self?.canGoBack = $0 }.store(in: &watchers)
        webView.publisher(for: \.canGoForward).receive(on: RunLoop.main).sink { [weak self] in self?.canGoForward = $0 }.store(in: &watchers)
        webView.publisher(for: \.isLoading).receive(on: RunLoop.main).sink { [weak self] in self?.isLoading = $0 }.store(in: &watchers)
    }
}

private struct BrowserView: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
