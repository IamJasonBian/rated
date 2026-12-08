import AVKit
import SwiftUI

/// Full-screen coach / debug stream player with lifecycle teardown and error surfacing.
struct CoachStreamPlayer: View {
    var url: URL
    var seekSeconds: Double? = nil
    var onClose: () -> Void
    var onError: ((String) -> Void)? = nil
    @State private var waiting = true

    var body: some View {
        ZStack(alignment: .topTrailing) {
            StreamPlayerRepresentable(
                url: url,
                seekSeconds: seekSeconds,
                onReady: { waiting = false },
                onError: onError
            )
            .ignoresSafeArea()
            if waiting {
                VStack(spacing: 12) {
                    ProgressView().tint(.white).scaleEffect(1.2)
                    Text("Loading stream…")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.85))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black.opacity(0.55).ignoresSafeArea())
                .allowsHitTesting(false)
            }
            Button {
                Haptics.light()
                onClose()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.white)
                    .padding(16)
            }
            .accessibilityLabel("Close stream")
            .accessibilityIdentifier("stream-close")
        }
        .background(Color.black.ignoresSafeArea())
        .onChange(of: url) { _, _ in waiting = true }
    }
}

struct StreamPlayerRepresentable: UIViewControllerRepresentable {
    var url: URL
    var seekSeconds: Double? = nil
    var onReady: (() -> Void)? = nil
    var onError: ((String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onReady: onReady, onError: onError)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.showsPlaybackControls = true
        context.coordinator.attach(url: url, seekSeconds: seekSeconds, to: vc)
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        context.coordinator.onReady = onReady
        context.coordinator.onError = onError
        if context.coordinator.currentURL != url {
            context.coordinator.attach(url: url, seekSeconds: seekSeconds, to: vc)
        }
    }

    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.teardown(vc)
    }

    final class Coordinator: NSObject {
        var onReady: (() -> Void)?
        var onError: ((String) -> Void)?
        private(set) var currentURL: URL?
        private var statusObservation: NSKeyValueObservation?
        private var stallTask: Task<Void, Never>?
        private var externalObservation: NSKeyValueObservation?

        init(onReady: (() -> Void)?, onError: ((String) -> Void)?) {
            self.onReady = onReady
            self.onError = onError
        }

        func attach(url: URL, seekSeconds: Double?, to vc: AVPlayerViewController) {
            teardown(vc)
            currentURL = url
            // Movie audio must ignore the silent switch; the default and the login video's .ambient do not.
            let audio = AVAudioSession.sharedInstance()
            try? audio.setCategory(.playback, mode: .moviePlayback)
            try? audio.setActive(true)
            let (item, funnel) = makeItem(url)
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = true
            player.allowsExternalPlayback = true
            vc.player = player
            observeStatus(of: item)
            // Tailnet URLs are unreachable from an AirPlay receiver; swap to the public URL once routed.
            externalObservation = player.observe(\.isExternalPlaybackActive, options: [.new]) { [weak self, weak player] _, change in
                guard change.newValue == true else { return }
                DispatchQueue.main.async { if let player { self?.swapForExternalPlayback(player) } }
            }
            stallTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(funnel ? 45 : 12))
                guard !Task.isCancelled else { return }
                guard self?.currentURL == url else { return }
                if item.status != .readyToPlay {
                    self?.onError?("Stream never started — is Tailscale up, or try again on Funnel?")
                }
            }
            if let seekSeconds, seekSeconds > 0 {
                let t = CMTime(seconds: seekSeconds, preferredTimescale: 600)
                player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                    player.play()
                }
            } else {
                player.play()
            }
        }

        private func makeItem(_ url: URL) -> (AVPlayerItem, Bool) {
            let item = AVPlayerItem(url: url)
            // Short buffer on direct coach Tailscale; deep buffer only for Funnel media.
            let funnel = (url.host?.lowercased() ?? "").contains("tail70b2c1.ts.net")
            item.preferredForwardBufferDuration = funnel ? 45 : 8
            return (item, funnel)
        }

        private func swapForExternalPlayback(_ player: AVPlayer) {
            // External playback is starting: the stall watchdog must not fire during the item swap.
            stallTask?.cancel()
            stallTask = nil
            guard let current = (player.currentItem?.asset as? AVURLAsset)?.url else { return }
            let target = StreamHost.routedURL(current: current, externalActive: true)
            guard target != current else { return }
            let resume = player.currentTime()
            let (item, _) = makeItem(target)
            observeStatus(of: item)
            player.replaceCurrentItem(with: item)
            player.seek(to: resume, toleranceBefore: .zero, toleranceAfter: .zero) { _ in player.play() }
        }

        private func observeStatus(of item: AVPlayerItem) {
            statusObservation?.invalidate()
            statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                DispatchQueue.main.async {
                    switch item.status {
                    case .readyToPlay:
                        self?.stallTask?.cancel()
                        self?.onReady?()
                    case .failed:
                        self?.stallTask?.cancel()
                        let message = item.error?.localizedDescription ?? "Couldn't play this stream"
                        self?.onError?(message)
                    default:
                        break
                    }
                }
            }
        }

        func teardown(_ vc: AVPlayerViewController) {
            stallTask?.cancel()
            stallTask = nil
            statusObservation?.invalidate()
            statusObservation = nil
            externalObservation?.invalidate()
            externalObservation = nil
            let hadPlayer = vc.player != nil
            vc.player?.pause()
            vc.player?.replaceCurrentItem(with: nil)
            vc.player = nil
            currentURL = nil
            // Hand the audio route back so the user's music can resume.
            if hadPlayer { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        }
    }
}
