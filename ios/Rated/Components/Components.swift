import SafariServices
import SwiftUI
import WebKit

/// Poster with a titled placeholder while loading or when the URL is missing (components/Poster.jsx).
struct PosterView: View {
    var url: String?
    var title: String?
    var width: CGFloat?
    var height: CGFloat
    var radius: CGFloat = 8

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: radius).fill(W.border.opacity(0.6))
            if let url, let u = URL(string: url) {
                AsyncImage(url: u) { phase in
                    if let img = phase.image {
                        img.resizable().scaledToFill()
                    } else {
                        placeholder
                    }
                }
            } else {
                placeholder
            }
        }
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil)
        .clipShape(RoundedRectangle(cornerRadius: radius))
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        Text(height < 80 ? "" : title ?? "")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(W.dim)
            .multilineTextAlignment(.center)
            .padding(4)
    }
}

enum BadgeColor { case red, purple, orange, gold, green, blue }

struct BadgeView: View {
    var text: String
    var color: BadgeColor = .red

    private var tint: Color {
        switch color {
        case .red: W.accent
        case .purple: W.purple
        case .orange: W.orange
        case .gold: W.gold
        case .green: W.green
        case .blue: W.blue
        }
    }

    var body: some View {
        Text(verbatim: text)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(tint.opacity(0.15)))
            .overlay(Capsule().stroke(tint.opacity(0.35), lineWidth: 1))
            .fixedSize()
    }
}

struct AvatarView: View {
    var initial: String
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            Circle().fill(W.border)
            Text(initial).font(.title2.weight(.semibold)).foregroundStyle(W.text).lineLimit(1).minimumScaleFactor(0.5)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct SectionLabel: View {
    var text: String
    var body: some View {
        Text(verbatim: text).font(.subheadline.weight(.semibold)).foregroundStyle(W.dim)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension View {
    /// Extends a small control's tappable area past its visual bounds without moving layout.
    func hitArea(_ inset: CGFloat = 14) -> some View {
        contentShape(Rectangle().inset(by: -inset))
    }
}

/// Filter / quality capsule (Profile playback buckets, stream quality, genre filters).
/// Not the movie-detail action look — use `HeroChip` for Streams / Trailer / Rank / Save / Review.
struct Chip: View {
    var label: String
    var selected: Bool
    var systemImage: String? = nil
    /// Larger tap target for filter rows; off for inline badges inside cards.
    var hitTarget: Bool = true
    var action: (() -> Void)? = nil

    var body: some View {
        let capsule = HStack(spacing: 6) {
            if let systemImage {
                Image(systemName: systemImage).font(.caption.weight(.bold))
            }
            Text(verbatim: label).font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(selected ? W.accent : W.dim)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(Capsule().fill(selected ? W.accentDim : W.card))
        .overlay(Capsule().stroke(selected ? W.accent : W.border, lineWidth: 1))

        if let action {
            Button(action: { Haptics.light(); action() }) {
                capsule
                    .frame(minHeight: hitTarget ? 44 : 0)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            capsule
                .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

/// Glass capsule for movie-detail hero + action buttons (Streams / Trailer / Rank / Save / Review).
struct HeroChip: View {
    var label: String
    var systemImage: String
    var selected: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: systemImage).font(.caption.weight(.bold))
                Text(verbatim: label).font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Capsule().fill(.black.opacity(selected ? 0.78 : 0.6)))
            .overlay(Capsule().stroke(selected ? W.accent.opacity(0.75) : .white.opacity(0.3), lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Primary / secondary pill button (components/Btn.jsx).
struct RatedButton: View {
    enum Style { case accent, outline, tinted(Color) }
    var title: String
    var style: Style = .accent
    var small = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(small ? .subheadline.weight(.semibold) : .headline)
                .foregroundStyle(fg)
                .frame(maxWidth: .infinity, minHeight: small ? 36 : 48)
                .background(RoundedRectangle(cornerRadius: small ? 10 : 12).fill(bg))
                .overlay(RoundedRectangle(cornerRadius: small ? 10 : 12).stroke(stroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    private var fg: Color {
        switch style {
        case .accent: .white
        case .outline: W.text
        case .tinted(let c): c
        }
    }
    private var bg: Color {
        switch style {
        case .accent: W.accent
        case .outline: W.card
        case .tinted(let c): c.opacity(0.13)
        }
    }
    private var stroke: Color {
        switch style {
        case .accent: .clear
        case .outline: W.border
        case .tinted(let c): c.opacity(0.6)
        }
    }
}

/// Segmented underline tab bar used by Profile.
struct UnderlineTabs<Key: Hashable>: View {
    var tabs: [(Key, String)]
    @Binding var selection: Key

    var body: some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.0) { key, label in
                Button {
                    Haptics.light()
                    withAnimation(.snappy) { selection = key }
                } label: {
                    VStack(spacing: 6) {
                        Text(verbatim: label).font(.subheadline.weight(.semibold))
                            .foregroundStyle(selection == key ? W.accent : W.dim)
                        Rectangle().fill(selection == key ? W.accent : .clear).frame(height: 2)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .bottom)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == key ? .isSelected : [])
                .accessibilityIdentifier("tab-\(key)")
            }
        }
        .overlay(alignment: .bottom) { Rectangle().fill(W.border).frame(height: 1) }
    }
}

struct EmptyStateView: View {
    var title: String
    var subtitle: String

    var body: some View {
        VStack(spacing: 6) {
            Text(verbatim: title).font(.subheadline.weight(.semibold)).foregroundStyle(W.text)
            Text(verbatim: subtitle).font(.subheadline).foregroundStyle(W.dim).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 30)
    }
}

/// Pulsing placeholder block (components/Skeleton.jsx).
struct SkeletonBlock: View {
    var width: CGFloat?
    var height: CGFloat
    var radius: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        RoundedRectangle(cornerRadius: radius)
            .fill(W.border)
            .frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .opacity(dim ? 0.4 : 0.9)
            .onAppear { if !reduceMotion { withAnimation(.easeInOut(duration: 0.8).repeatForever()) { dim = true } } }
    }
}

/// Toast banner pinned above the tab bar.
/// Side-scrolling row that snaps to each item and runs to the screen edges.
/// `inset` must match the parent's horizontal padding so the first item
/// lines up with the rest of the page. Uses a plain HStack so every item
/// stays in the view tree (UI tests can find off-screen cards).
struct Carousel<Item, ID: Hashable, Content: View>: View {
    let items: [Item]
    let id: KeyPath<Item, ID>
    var spacing: CGFloat = 10
    var inset: CGFloat = 18
    @ViewBuilder let content: (Item) -> Content

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: spacing) {
                ForEach(items, id: id) { content($0) }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.viewAligned)
        .contentMargins(.horizontal, inset, for: .scrollContent)
        .padding(.horizontal, -inset)
    }
}

/// Shows `store.toast` at the bottom of whatever screen it is attached to.
/// Fire events with `store.showToast(...)`; attach `.toastHost()` to the root
/// and to every sheet or full-screen cover, since those draw above the root.
struct ToastHost: ViewModifier {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var bottomPadding: CGFloat = 24

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let t = store.toast {
                ToastView(toast: t)
                    .padding(.bottom, bottomPadding)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { store.toast = nil }
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: store.toast)
    }
}

extension View {
    func toastHost(bottomPadding: CGFloat = 24) -> some View { modifier(ToastHost(bottomPadding: bottomPadding)) }
}

struct ToastView: View {
    var toast: Toast

    var body: some View {
        Text(verbatim: toast.message)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14).padding(.vertical, 11)
            .background(RoundedRectangle(cornerRadius: 12).fill(toast.tone == .error ? W.accent : toast.tone == .warn ? W.orange : Color.black))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(W.border, lineWidth: 1))
            .shadow(color: .black.opacity(0.5), radius: 12, y: 6)
            .padding(.horizontal, 16)
            .accessibilityIdentifier("toast")
    }
}

/// Playback state for the inline trailer, driven by the YouTube IFrame API
/// (YouTube's own controls are off; `TrailerControls` draws Rated's).
@Observable
final class TrailerController {
    var ready = false
    var playing = false
    var buffering = true
    var ended = false
    var muted = false
    var scrubbing = false
    var current: Double = 0
    var duration: Double = 0
    var errorCode: Int?
    @ObservationIgnored weak var web: WKWebView?
    /// Not a YouTube code: the web process died twice for the same trailer.
    static let webProcessDied = -2

    func reset() {
        ready = false; playing = false; buffering = true; ended = false
        scrubbing = false; current = 0; duration = 0; errorCode = nil
    }

    private func js(_ call: String) {
        web?.evaluateJavaScript("window.player && player.\(call)", completionHandler: nil)
    }

    func togglePlay() {
        if ended { ended = false; seek(to: 0); js("playVideo()") }
        else { js(playing ? "pauseVideo()" : "playVideo()") }
    }
    func seek(to t: Double) { current = t; js("seekTo(\(t), true)") }
    func skip(_ delta: Double) { seek(to: min(max(0, current + delta), max(duration - 0.5, 0))) }
    func toggleMute() { muted.toggle(); js(muted ? "mute()" : "unMute()") }

    /// Messages posted from the page: ready, time, state, error.
    func handle(_ body: Any) {
        guard let msg = body as? [String: Any], let type = msg["t"] as? String else { return }
        switch type {
        case "ready":
            ready = true
            if let d = msg["d"] as? Double, d > 0 { duration = d }
        case "time":
            if !scrubbing, let c = msg["c"] as? Double { current = c }
            if let d = msg["d"] as? Double, d > 0 { duration = d }
        case "state":
            // YT.PlayerState: -1 unstarted, 0 ended, 1 playing, 2 paused, 3 buffering, 5 cued
            let s = msg["s"] as? Int ?? -1
            playing = s == 1
            buffering = s == 3
            ended = s == 0
            if s == 0 { current = duration }
        case "error":
            errorCode = msg["c"] as? Int ?? -1
            buffering = false
        case "log":
            #if DEBUG
            print("YTLOG", msg["m"] ?? "")
            #endif
        default:
            break
        }
    }
}

/// Chrome-less YouTube trailer (IFrame API, controls=0) in a WKWebView.
/// Touches never reach the iframe; `TrailerControls` sits on top.
struct TrailerPlayer: UIViewRepresentable {
    var videoKey: String
    var controller: TrailerController

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        var loadedKey: String?
        /// WebContent deaths for the current trailer; reset when the trailer changes.
        var crashCount = 0
        weak var controller: TrailerController?

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            controller?.handle(message.body)
        }

        /// The web process can die under us (seen on the iOS 26.3 simulator).
        /// Without this the controls would sit over a dead player forever:
        /// retry once, then show the "Watch on YouTube" fallback.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard let key = loadedKey else { return }
            crashCount += 1
            if crashCount == 1 {
                controller?.reset()
                webView.loadHTMLString(TrailerPlayer.html(key), baseURL: URL(string: TrailerPlayer.origin))
            } else {
                controller?.buffering = false
                controller?.errorCode = TrailerController.webProcessDied
            }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.userContentController.add(context.coordinator, name: "yt")
        let web = WKWebView(frame: .zero, configuration: config)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        web.isUserInteractionEnabled = false
        web.navigationDelegate = context.coordinator
        web.accessibilityIdentifier = "trailer-player"
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.controller = controller
        controller.web = web
        guard context.coordinator.loadedKey != videoKey else { return }
        context.coordinator.loadedKey = videoKey
        context.coordinator.crashCount = 0
        let ctl = controller
        DispatchQueue.main.async { ctl.reset() }
        // YouTube rejects embeds with no origin/referrer (error 152/153), so
        // load from an https base URL and pass the same origin to the player.
        web.loadHTMLString(Self.html(videoKey), baseURL: URL(string: Self.origin))
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "yt")
        web.loadHTMLString("", baseURL: nil)
    }

    static let origin = "https://\(Bundle.main.bundleIdentifier ?? "rated.app")"

    static func html(_ key: String) -> String {
        """
        <!doctype html><html><head><meta name="viewport" content="width=device-width,initial-scale=1">
        <style>html,body{margin:0;height:100%;background:#000;overflow:hidden}#p,iframe{position:absolute;inset:0;width:100%;height:100%;border:0;pointer-events:none}</style></head>
        <body><div id="p"></div>
        <script>
        var player;
        function post(m){window.webkit.messageHandlers.yt.postMessage(m)}
        function onYouTubeIframeAPIReady(){
          player=new YT.Player('p',{videoId:'\(key)',host:'https://www.youtube-nocookie.com',
            playerVars:{controls:0,playsinline:1,autoplay:1,rel:0,modestbranding:1,iv_load_policy:3,disablekb:1,fs:0,cc_load_policy:0,origin:'\(origin)'},
            events:{
              onReady:function(e){post({t:'ready',d:e.target.getDuration()});e.target.playVideo();
                setInterval(function(){if(player&&player.getCurrentTime){post({t:'time',c:player.getCurrentTime(),d:player.getDuration()})}},250)},
              onStateChange:function(e){post({t:'state',s:e.data})},
              onError:function(e){post({t:'error',c:e.data})}
            }});
        }
        </script>
        <script src="https://www.youtube.com/iframe_api"></script>
        </body></html>
        """
    }
}

/// Rated's own controls over the chrome-less trailer: tap to show/hide,
/// play/pause, skip 10s, scrub, mute; replay/next at the end; a YouTube
/// fallback when the owner blocks embedding.
struct TrailerControls: View {
    @Bindable var controller: TrailerController
    var hasNext: Bool
    var onNext: () -> Void
    var onOpenYouTube: () -> Void
    @State private var visible = true
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.opacity(visible || !controller.playing ? 0.35 : 0.001)
                .contentShape(Rectangle())
                .onTapGesture { visible.toggle(); scheduleHide() }
            if let code = controller.errorCode {
                errorView(code)
            } else if controller.ended {
                endView
            } else if visible || !controller.playing {
                overlay
            }
        }
        .animation(.easeInOut(duration: 0.2), value: visible)
        .animation(.easeInOut(duration: 0.2), value: controller.ended)
        .onChange(of: controller.playing) { _, playing in
            if playing { scheduleHide() } else { visible = true }
        }
    }

    private var overlay: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 36) {
                circleButton("gobackward.10", label: "Back 10 seconds") { controller.skip(-10); scheduleHide() }
                Group {
                    if controller.buffering || !controller.ready {
                        ProgressView().tint(.white).controlSize(.large)
                    } else {
                        circleButton(controller.playing ? "pause.fill" : "play.fill", size: 24,
                                     label: controller.playing ? "Pause" : "Play") { controller.togglePlay(); scheduleHide() }
                            .accessibilityIdentifier("trailer-play-pause")
                    }
                }
                .frame(width: 56, height: 56)
                circleButton("goforward.10", label: "Forward 10 seconds") { controller.skip(10); scheduleHide() }
            }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Text(Self.time(controller.current)).monospacedDigit()
                Slider(value: $controller.current, in: 0...max(controller.duration, 1)) { editing in
                    controller.scrubbing = editing
                    if !editing { controller.seek(to: controller.current) }
                    scheduleHide()
                }
                .tint(W.accent)
                .accessibilityIdentifier("trailer-scrubber")
                Text(Self.time(controller.duration)).monospacedDigit()
                Button { controller.toggleMute(); scheduleHide() } label: {
                    Image(systemName: controller.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel(controller.muted ? "Unmute" : "Mute")
                .accessibilityIdentifier("trailer-mute")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12).padding(.bottom, 6)
        }
        .transition(.opacity)
    }

    private var endView: some View {
        HStack(spacing: 12) {
            pill("arrow.counterclockwise", "Replay") { controller.togglePlay() }
                .accessibilityIdentifier("trailer-replay")
            if hasNext {
                pill("forward.end.fill", "Next trailer", action: onNext)
                    .accessibilityIdentifier("trailer-next")
            }
        }
        .transition(.opacity)
    }

    private func errorView(_ code: Int) -> some View {
        VStack(spacing: 10) {
            Text("This trailer can't play in Rated").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
            pill("arrow.up.right.square", "Watch on YouTube", action: onOpenYouTube)
                .accessibilityIdentifier("trailer-error-youtube")
        }
    }

    private func circleButton(_ icon: String, size: CGFloat = 16, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: size, weight: .bold)).foregroundStyle(.white)
                .frame(width: size * 2.4, height: size * 2.4)
                .background(Circle().fill(.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func pill(_ icon: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Capsule().fill(.black.opacity(0.55)))
                .overlay(Capsule().stroke(.white.opacity(0.3)))
        }
        .buttonStyle(.plain)
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled, controller.playing, !controller.scrubbing { visible = false }
        }
    }

    static func time(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "0:00" }
        let t = Int(s.rounded(.down))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// In-app Safari for trailers and external links.
struct SafariView: UIViewControllerRepresentable {
    var url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController { SFSafariViewController(url: url) }
    func updateUIViewController(_ vc: SFSafariViewController, context: Context) {}
}

/// Full-screen pinch-to-zoom image viewer (components/ImageViewer.jsx).
struct ImageViewer: View {
    var url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            AsyncImage(url: url) { img in
                img.resizable().scaledToFit()
            } placeholder: { ProgressView().tint(.white) }
                .scaleEffect(scale * pinch)
                .gesture(MagnifyGesture().updating($pinch) { v, s, _ in s = v.magnification }
                    .onEnded { v in scale = max(1, min(4, scale * v.magnification)) })
                .onTapGesture(count: 2) { withAnimation { scale = scale > 1 ? 1 : 2 } }
        }
        .onTapGesture { dismiss() }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Text("Close").font(.body.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
            }
            .hitArea()
            .padding()
        }
    }
}

struct IdentifiableURL: Identifiable {
    var url: URL
    var id: String { url.absoluteString }
}
