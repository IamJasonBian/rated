import SwiftUI

/// Server-driven rails (picks, chain, wall), rendered in the order sent.
struct HomeView: View {
    @Environment(AppStore.self) private var store
    @State private var loaded = false
    @State private var failed = false
    @State private var rails: [HomeRail] = []

    private var visible: [HomeRail] { rails.filter { !$0.items.isEmpty } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                header.padding(.horizontal, 18)
                if !loaded {
                    skeleton.padding(.horizontal, 18)
                } else if failed {
                    errorBanner.padding(.horizontal, 18)
                } else if visible.isEmpty {
                    Text("Rate a few films to get picks.").font(.subheadline).foregroundStyle(W.dim)
                        .padding(.horizontal, 18).accessibilityIdentifier("home-empty")
                } else {
                    ForEach(visible) { RailView(rail: $0) }
                }
            }
            .padding(.bottom, 24)
        }
        .background(W.bg)
        .toolbar(.hidden, for: .navigationBar)
        .refreshable { Catalog.shared.invalidate(); await load() }
        .task {
            guard !loaded else { return }
            await load()
            withAnimation { loaded = true }
        }
        .onChange(of: store.homeRefresh) { Task { await load() } }
    }

    private func load() async {
        let r = await Catalog.shared.home(store.userId)
        failed = r == nil
        rails = r ?? []
    }

    private var header: some View {
        HStack {
            Text("Rated").font(.title2.weight(.bold)).foregroundStyle(W.text)
            Spacer()
        }
        .padding(.top, 6)
    }

    private var skeleton: some View {
        VStack(alignment: .leading, spacing: 12) {
            SkeletonBlock(width: 90, height: 11)
            HStack(spacing: 10) { ForEach(0..<3, id: \.self) { _ in SkeletonBlock(width: 105, height: 148, radius: 12) } }
        }
    }

    private var errorBanner: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Couldn't load movies").font(.subheadline.weight(.semibold)).foregroundStyle(W.text)
                Text("Check your connection and try again.").font(.subheadline).foregroundStyle(W.dim)
            }
            Spacer()
            Button("Retry") { Task { loaded = false; await load(); loaded = true } }.font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("home-retry")
        }
        .card(radius: 12, fill: W.orangeDim, stroke: W.orange.opacity(0.4), padding: 10)
    }
}
