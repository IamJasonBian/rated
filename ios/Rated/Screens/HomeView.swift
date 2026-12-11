import SwiftUI

/// Popular films from the catalog (HomeScreen.jsx highlights).
struct HomeView: View {
    @Environment(AppStore.self) private var store
    @State private var loaded = false
    @State private var highlights: [Movie] = []
    @State private var forYou: [(movie: Movie, because: [String])] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Group {
                    header
                    if !loaded {
                        skeleton
                    } else if highlights.isEmpty {
                        errorBanner
                    } else {
                        if !forYou.isEmpty {
                            SectionLabel(text: "For you")
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(alignment: .top, spacing: 10) {
                                    ForEach(forYou, id: \.movie.id) { rec in forYouCard(rec.movie, because: rec.because) }
                                }
                            }
                            .accessibilityIdentifier("home-for-you")
                        }
                        SectionLabel(text: "Highlights")
                    }
                }
                .padding(.horizontal, 18)
                if loaded, !highlights.isEmpty {
                    // Poster wall: full-bleed, square corners, hairline gaps.
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: Self.wallGap)], spacing: Self.wallGap) {
                        ForEach(highlights) { m in wallPoster(m) }
                    }
                    .accessibilityIdentifier("home-highlights")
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
    }

    private func load() async {
        async let pop = Catalog.shared.popular()
        async let recs: [(movie: Movie, because: [String])] = {
            if let uid = store.userId { return await Catalog.shared.forYou(uid) }
            return []
        }()
        let (popular, picks) = await (pop, recs)
        highlights = popular
        forYou = picks
    }

    private func forYouCard(_ m: Movie, because: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            NavigationLink(value: Route.movie(m)) {
                PosterView(url: m.posterURL, title: m.title, width: 105, height: 148, radius: 12)
            }
            .accessibilityIdentifier("foryou-\(m.id)")
            Text(m.title).font(.subheadline.weight(.semibold)).foregroundStyle(W.text).lineLimit(1)
            if !because.isEmpty {
                Text("Loved by \(because.prefix(2).joined(separator: ", "))")
                    .font(.subheadline).foregroundStyle(W.dim).lineLimit(2)
            }
        }
        .frame(width: 105)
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

    private static let wallGap: CGFloat = 2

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
