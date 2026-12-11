import SwiftUI

/// Settings → Downloads: the caching mode, total size and "Remove all".
struct DownloadsSettings: View {
    @Environment(AppStore.self) private var store
    @AppStorage(StreamCache.modeKey) private var keepStreams = false
    @AppStorage(StreamCache.cellularKey) private var allowCellular = false

    var body: some View {
        Form {
            Section {
                Toggle("Keep played streams on this phone", isOn: $keepStreams)
                    .accessibilityIdentifier("keep-streams-toggle")
                Toggle("Allow downloads on cellular", isOn: $allowCellular)
            } footer: {
                Text("A stream you play is also saved here, then plays from this phone: instant start, smooth seeking, works offline. Turning this off keeps what is already saved.")
                    .font(.subheadline)
            }
            .listRowBackground(W.card)
            Section {
                HStack {
                    Text("On this phone")
                    Spacer()
                    Text(ByteCountFormatter.string(fromByteCount: store.streamCache.totalBytes, countStyle: .file))
                        .foregroundStyle(W.dim)
                }
                Button("Remove all downloads", role: .destructive) { store.streamCache.removeAll() }
                    .accessibilityIdentifier("remove-all-downloads")
            }
            .listRowBackground(W.card)
        }
    }
}

/// One small label for a Profile playback row: progress while downloading, "On this phone" when cached.
struct StreamCacheBadge: View {
    @Environment(AppStore.self) private var store
    let infoHash: String

    var body: some View {
        let hash = infoHash.lowercased()
        switch store.streamCache.entries[hash] {
        case .downloading(let progress):
            menu(hash, "arrow.down.circle", "\(Int((progress * 100).rounded()))%", "Cancel download")
        case .cached:
            menu(hash, "checkmark.circle.fill", "On this phone", "Remove from phone")
        case .failed, nil:
            EmptyView()
        }
    }

    private func menu(_ hash: String, _ icon: String, _ text: String, _ action: String) -> some View {
        Menu {
            Button(action, role: .destructive) { store.streamCache.remove(infoHash: hash) }
        } label: {
            Label(text, systemImage: icon).font(.footnote).foregroundStyle(W.dim)
        }
        .accessibilityIdentifier("stream-cache-\(hash)")
    }
}
