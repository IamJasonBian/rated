import SwiftUI

/// One Home rail: `picks` and `chain` are horizontal rows, `wall` is the full-width poster grid.
struct RailView: View {
    @Environment(AppStore.self) private var store
    let rail: HomeRail

    private static let wallGap: CGFloat = 2

    /// Keeps the identifiers UI tests already use for the two fixed sections.
    private var identifier: String {
        switch rail.id {
        case "for_you" where rail.kind == .picks: "home-for-you"
        case "highlights" where rail.kind == .wall: "home-highlights"
        default: rail.kind == .chain ? "home-chain-\(rail.id)" : "home-rail-\(rail.id)"
        }
    }

    var body: some View {
        switch rail.kind {
        case .picks, .chain:
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: rail.title).padding(.horizontal, 18)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: rail.kind == .chain ? 6 : 10) {
                        ForEach(Array(rail.items.enumerated()), id: \.offset) { i, item in
                            if rail.kind == .chain, i > 0 { arrow }
                            card(item)
                        }
                    }
                    .padding(.horizontal, 18)
                }
                .accessibilityIdentifier(identifier)
            }
        case .wall:
            VStack(alignment: .leading, spacing: 10) {
                SectionLabel(text: rail.title).padding(.horizontal, 18)
                // Poster wall: full-bleed, square corners, hairline gaps.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: Self.wallGap)], spacing: Self.wallGap) {
                    ForEach(rail.items, id: \.movie.id) { wallPoster($0.movie) }
                }
                .accessibilityIdentifier(identifier)
            }
        }
    }

    private var arrow: some View {
        Image(systemName: "arrow.right").font(.subheadline.weight(.semibold)).foregroundStyle(W.dim)
            .frame(height: 148)
    }

    private func card(_ item: HomeRailItem) -> some View {
        let m = item.movie
        return VStack(alignment: .leading, spacing: 4) {
            NavigationLink(value: Route.movie(m)) {
                PosterView(url: m.posterURL, title: m.title, width: 105, height: 148, radius: 12)
            }
            .accessibilityIdentifier(rail.kind == .picks ? "foryou-\(m.id)" : "chain-\(m.id)")
            Text(m.title).font(.subheadline.weight(.semibold)).foregroundStyle(W.text).lineLimit(1)
            if let c = item.caption, !c.isEmpty {
                Text(c).font(.subheadline).foregroundStyle(W.dim).lineLimit(2)
            }
        }
        .frame(width: 105)
    }

    private func wallPoster(_ m: Movie) -> some View {
        let saved = store.savedMovies.contains(m.id)
        return NavigationLink(value: Route.movie(m)) {
            Color.clear
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay {
                    GeometryReader { g in
                        PosterView(url: m.posterURL, title: m.title, width: g.size.width, height: g.size.height, radius: 0)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if let r = m.trendingRank, r <= 3 {
                        Text("#\(r)").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(W.accent)).padding(6)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if saved {
                        Image(systemName: "bookmark.fill").font(.caption.weight(.semibold)).foregroundStyle(.white)
                            .padding(5).background(Circle().fill(W.blue)).padding(6)
                    }
                }
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(saved ? "Unsave" : "Save", systemImage: saved ? "bookmark.slash" : "bookmark") { store.toggleSaved(m) }
        }
        .accessibilityLabel(m.title)
        .accessibilityIdentifier("highlight-\(m.id)")
    }
}
