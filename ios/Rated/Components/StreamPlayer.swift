import AVKit
import SwiftUI

/// Full-screen coach / debug stream player with lifecycle teardown and error surfacing.
struct CoachStreamPlayer: View {
    var url: URL
    var seekSeconds: Double? = nil
    var onClose: () -> Void
    var onError: ((String) -> Void)? = nil

    var body: some View {
        ZStack(alignment: .topTrailing) {
            StreamPlayerRepresentable(url: url, seekSeconds: seekSeconds, onError: onError)
                .ignoresSafeArea()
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
    }
}

struct StreamPlayerRepresentable: UIViewControllerRepresentable {
    var url: URL
    var seekSeconds: Double? = nil
    var onError: ((String) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator(onError: onError)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.showsPlaybackControls = true
        context.coordinator.attach(url: url, seekSeconds: seekSeconds, to: vc)
        return vc
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        context.coordinator.onError = onError
        if context.coordinator.currentURL != url {
            context.coordinator.attach(url: url, seekSeconds: seekSeconds, to: vc)
        }
    }

    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.teardown(vc)
    }

    final class Coordinator: NSObject {
        var onError: ((String) -> Void)?
        private(set) var currentURL: URL?
        private var statusObservation: NSKeyValueObservation?

        init(onError: ((String) -> Void)?) {
            self.onError = onError
        }

        func attach(url: URL, seekSeconds: Double?, to vc: AVPlayerViewController) {
            teardown(vc)
            currentURL = url
            let item = AVPlayerItem(url: url)
            // Short buffer on direct coach Tailscale; deep buffer only for Funnel media.
            let host = url.host?.lowercased() ?? ""
            let funnel = host.contains("tail70b2c1.ts.net")
            item.preferredForwardBufferDuration = funnel ? 45 : 8
            let player = AVPlayer(playerItem: item)
            player.automaticallyWaitsToMinimizeStalling = true
            vc.player = player
            statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                guard item.status == .failed else { return }
                let message = item.error?.localizedDescription ?? "Couldn't play this stream"
                DispatchQueue.main.async { self?.onError?(message) }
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

        func teardown(_ vc: AVPlayerViewController) {
            statusObservation?.invalidate()
            statusObservation = nil
            vc.player?.pause()
            vc.player?.replaceCurrentItem(with: nil)
            vc.player = nil
            currentURL = nil
        }
    }
}
