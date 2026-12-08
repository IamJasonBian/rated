import SwiftUI

/// Movie detail (MovieDetailScreen.jsx): backdrop, trailer, rating,
/// rank/save/review actions and cast.
struct MovieDetailView: View {
    @Environment(AppStore.self) private var store
    let movie: Movie
    @State private var m: Movie?
    @State private var showReview = false
    @State private var safariURL: IdentifiableURL?
    @State private var playingTrailer: Trailer?
    @State private var playingStream: IdentifiableURL?
    @State private var trailerCtl = TrailerController()
    @State private var viewerURL: IdentifiableURL?
    @State private var synopsisExpanded = false
    @State private var reviews: [APIMovieReview] = []
    @State private var streams: [TorrentStream] = []
    @State private var downloaded: Set<String> = []
    @State private var streamFetch: StreamFetch = .idle
    @State private var pickedQuality: String?
    @State private var streamNote: String?
    @State private var prepareTask: Task<Void, Never>?
    @State private var jumpToStreams = false

    private enum StreamFetch { case idle, loading, ready, failed }

    var body: some View {
        let m = self.m ?? movie
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero(m).id("detail-top")
                VStack(alignment: .leading, spacing: 14) {
                    titleBlock(m)
                    statsRow(m)
                    if !m.genres.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(m.genres, id: \.self) { g in
                                    Text(g).font(.subheadline.weight(.semibold)).foregroundStyle(W.dim)
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .background(Capsule().fill(W.card)).overlay(Capsule().stroke(W.border))
                                }
                            }
                        }
                    }
                    if !m.synopsis.isEmpty {
                        Text(m.synopsis).font(.body).foregroundStyle(W.text.opacity(0.85)).lineSpacing(3)
                            .lineLimit(synopsisExpanded ? nil : 4)
                            .onTapGesture { withAnimation { synopsisExpanded.toggle() } }
                    }
                    actionRow(m)
                    streamsSection(m).id("streams-section")
                    trailersRow(m)
                    reviewsRow
                    if !m.cast.isEmpty { castRow(m) }
                }
                .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 30)
            }
        }
        .onChange(of: playingTrailer) { _, t in
            if t != nil { withAnimation { proxy.scrollTo("detail-top", anchor: .top) } }
        }
        .onChange(of: jumpToStreams) { _, go in
            guard go else { return }
            withAnimation(.easeInOut(duration: 0.25)) { proxy.scrollTo("streams-section", anchor: .top) }
            jumpToStreams = false
        }
        }
        .background(W.bg)
        .ignoresSafeArea(edges: .top)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .sheet(isPresented: $showReview) { ReviewSheet(movie: m, existing: nil).toastHost().presentationDetents([.large]) }
        .sheet(item: $safariURL) { SafariView(url: $0.url).ignoresSafeArea() }
        .fullScreenCover(item: $viewerURL) { ImageViewer(url: $0.url) }
        .fullScreenCover(item: $playingStream) { item in
            CoachStreamPlayer(url: item.url, onClose: {
                playingStream = nil
            }, onError: { message in
                playingStream = nil
                store.showToast(message, .error)
            })
        }
        .onDisappear {
            prepareTask?.cancel()
            prepareTask = nil
            streamNote = nil
        }
        .task(id: movie.id) {
            prepareTask?.cancel()
            prepareTask = nil
            playingTrailer = nil
            playingStream = nil
            streams = []
            downloaded = []
            streamFetch = .idle
            pickedQuality = nil
            streamNote = nil
            async let r = APIClient.shared.movieReviews(movie.id)
            let detailed = await Catalog.shared.detail(movie)
            self.m = detailed
            reviews = await r ?? []
            guard let imdb = detailed.imdbId ?? movie.imdbId else { return }
            streamFetch = .loading
            async let have = StreamHost.downloaded()
            if let found = await Torrentio.streams(imdbId: imdb) {
                let have = await have
                if Task.isCancelled { return }
                streams = found
                downloaded = have
                streamFetch = .ready
            } else if !Task.isCancelled {
                streamFetch = .failed
            }
        }
    }

    @ViewBuilder
    private func hero(_ m: Movie) -> some View {
        if let t = playingTrailer { trailerHero(t) }
        else { posterHero(m) }
    }

    /// Hero while a trailer plays: 16:9 player pinned to the bottom so it
    /// clears the status bar, with close and open-in-YouTube controls.
    private func trailerHero(_ t: Trailer) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Text(t.title).font(.footnote.weight(.semibold)).foregroundStyle(.white.opacity(0.85)).lineLimit(1)
                Spacer()
                Button {
                    safariURL = URL(string: "https://www.youtube.com/watch?v=\(t.videoKey)").map(IdentifiableURL.init)
                } label: {
                    Image(systemName: "arrow.up.right.square").font(.subheadline.weight(.semibold))
                }
                .accessibilityLabel("Open trailer in YouTube")
                .accessibilityIdentifier("trailer-open-youtube")
                Button {
                    Haptics.light()
                    playingTrailer = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3)
                }
                .accessibilityLabel("Close trailer")
                .accessibilityIdentifier("trailer-close")
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            ZStack {
                TrailerPlayer(videoKey: t.videoKey, controller: trailerCtl)
                TrailerControls(
                    controller: trailerCtl,
                    hasNext: nextTrailer(after: t) != nil,
                    onNext: { if let n = nextTrailer(after: t) { playingTrailer = n } },
                    onOpenYouTube: { safariURL = URL(string: "https://www.youtube.com/watch?v=\(t.videoKey)").map(IdentifiableURL.init) }
                )
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 320)
        .background(Color.black)
        .transition(.opacity)
    }

    private func nextTrailer(after t: Trailer) -> Trailer? {
        let list = (m ?? movie).trailers
        guard let i = list.firstIndex(of: t), i + 1 < list.count else { return nil }
        return list[i + 1]
    }

    private func posterHero(_ m: Movie) -> some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let b = m.backdropURL ?? m.posterURL, let u = URL(string: b) {
                    AsyncImage(url: u) { $0.resizable().scaledToFill() } placeholder: { W.card }
                        .onTapGesture { Haptics.light(); viewerURL = IdentifiableURL(url: u) }
                } else {
                    LinearGradient(colors: [W.accent.opacity(0.3), W.bg], startPoint: .top, endPoint: .bottom)
                }
            }
            .frame(height: 260).frame(minWidth: 0, maxWidth: .infinity).clipped()
            LinearGradient(colors: [.clear, W.bg], startPoint: .center, endPoint: .bottom).allowsHitTesting(false)
            HStack(alignment: .bottom) {
                PosterView(url: m.posterURL, title: m.title, width: 76, height: 106, radius: 10)
                    .shadow(radius: 10)
                    .onTapGesture { if let p = m.posterURL, let u = URL(string: p) { viewerURL = IdentifiableURL(url: u) } }
                Spacer()
                if m.imdbId != nil {
                    HeroChip(label: "Streams", systemImage: "play.rectangle.fill", selected: true) {
                        jumpToStreams = true
                    }
                    .accessibilityLabel("Show streams")
                    .accessibilityIdentifier("open-streams")
                }
                if let t = m.primaryTrailer {
                    HeroChip(label: "Play Trailer", systemImage: "play.fill", selected: true) {
                        Haptics.medium()
                        withAnimation(.easeInOut(duration: 0.25)) { playingTrailer = t }
                    }
                    .accessibilityIdentifier("play-trailer")
                }
            }
            .padding(.horizontal, 18).padding(.bottom, 2)
        }
        .frame(height: 260)
    }

    private func titleBlock(_ m: Movie) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(m.title).font(.title2.weight(.bold)).foregroundStyle(W.text)
                    .accessibilityIdentifier("detail-title")
                if m.isInternational, let l = m.originalLanguage { BadgeView(text: l.uppercased(), color: .purple) }
            }
            if let o = m.originalTitle, o != m.title { Text(o).font(.subheadline).foregroundStyle(W.dim) }
            Text([m.releaseYear.map(String.init), m.runtimeLabel, m.directors.first].compactMap { $0 }.joined(separator: " · "))
                .font(.subheadline).foregroundStyle(W.dim)
        }
    }

    private func statsRow(_ m: Movie) -> some View {
        HStack(spacing: 8) {
            if let a = m.avgUserRating { statBox(String(format: "%.1f", a), "TMDB", W.gold) }
        }
    }

    private func statBox(_ v: String, _ l: String, _ c: Color) -> some View {
        VStack(spacing: 2) {
            Text(v).font(.headline).foregroundStyle(c)
            Text(l).font(.subheadline.weight(.semibold)).foregroundStyle(W.dim)
        }
        .frame(minWidth: 58).card(radius: 10, padding: 8)
    }

    private func actionRow(_ m: Movie) -> some View {
        let saved = store.savedMovies.contains(m.id)
        let ranked = store.rankedIds.contains(m.id)
        return HStack(spacing: 8) {
            HeroChip(
                label: ranked ? "Ranked" : "Rank",
                systemImage: ranked ? "chart.bar.fill" : "chart.bar",
                selected: ranked
            ) { store.startRank(m) }
            .accessibilityIdentifier("detail-rank")
            HeroChip(
                label: saved ? "Saved" : "Save",
                systemImage: saved ? "bookmark.fill" : "bookmark",
                selected: saved
            ) { store.toggleSaved(m) }
            .accessibilityIdentifier("detail-save")
            HeroChip(label: "Review", systemImage: "text.bubble") { showReview = true }
                .accessibilityIdentifier("detail-review")
        }
    }

    private func castRow(_ m: Movie) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "Cast")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(Array(m.cast.prefix(8).enumerated()), id: \.offset) { _, c in
                        VStack(spacing: 4) {
                            Group {
                                if let p = c.profileURL, let u = URL(string: p) {
                                    AsyncImage(url: u) { $0.resizable().scaledToFill() } placeholder: { W.card }
                                } else { W.card }
                            }
                            .frame(width: 48, height: 48).background(Circle().fill(W.card)).clipShape(Circle())
                            Text(c.name.split(separator: " ").last.map(String.init) ?? c.name).font(.subheadline.weight(.semibold)).foregroundStyle(W.text).lineLimit(1)
                        }
                        .frame(width: 84)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var reviewsRow: some View {
        if !reviews.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: "Reviews")
                Carousel(items: reviews, id: \.user_id) { r in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("\(r.rating)/10").font(.subheadline.weight(.bold)).foregroundStyle(W.gold)
                            if let u = r.username { Text("@\(u)").font(.subheadline).foregroundStyle(W.dim).lineLimit(1) }
                        }
                        Text(r.text).font(.subheadline).foregroundStyle(W.text).lineLimit(3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(width: 220, alignment: .leading)
                    .card(radius: 10, padding: 12)
                    .accessibilityIdentifier("review-\(r.user_id)")
                }
            }
        }
    }

    /// Torrentio streams for this title. A row opens the magnet in a torrent
    /// app, or a direct URL in Safari when the addon returned one.
    @ViewBuilder
    private func streamsSection(_ m: Movie) -> some View {
        if m.imdbId != nil {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: streamHeading)
                    .accessibilityIdentifier("streams-section")
                if let streamNote {
                    Text(streamNote).font(.subheadline).foregroundStyle(W.dim)
                }
                switch streamFetch {
                case .idle, .loading:
                    ProgressView().tint(W.dim).frame(maxWidth: .infinity, alignment: .leading)
                case .failed:
                    Text("Couldn't load streams.").font(.subheadline).foregroundStyle(W.dim)
                case .ready where streams.isEmpty:
                    Text("No streams found.").font(.subheadline).foregroundStyle(W.dim)
                case .ready:
                    if buckets.count > 1 {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(buckets, id: \.self) { b in
                                    Chip(label: b, selected: b == activeBucket) { pickedQuality = b }
                                        .accessibilityIdentifier("stream-quality-\(b)")
                                }
                            }
                        }
                    }
                    ForEach(Array(visibleStreams.enumerated()), id: \.element.id) { index, s in
                        Button { openStream(s) } label: { streamRow(s) }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(s.bucket), \(s.releaseName), \(s.seeders) seeders")
                            .accessibilityIdentifier("stream-row-\(index)")
                    }
                }
            }
        }
    }

    private var buckets: [String] {
        let present = Set(streams.map(\.bucket))
        return ["4K", "1080p", "720p", "SD"].filter(present.contains)
    }

    private var activeBucket: String {
        if let pickedQuality, buckets.contains(pickedQuality) { return pickedQuality }
        let have = Set(streams.filter { $0.isDownloaded(in: downloaded) }.map(\.bucket))
        if let b = buckets.first(where: have.contains), !have.contains("1080p") { return b }
        if buckets.contains("1080p") { return "1080p" }
        return buckets.first ?? "1080p"
    }

    private var visibleStreams: [TorrentStream] {
        // Show twice the prior shelf so 4K / options stay useful without leaving detail.
        Array(TorrentStream.ranked(streams.filter { $0.bucket == activeBucket }, downloaded: downloaded).prefix(16))
    }

    private var streamHeading: String {
        guard streamFetch == .ready, !streams.isEmpty else { return "Streams" }
        let total = streams.filter { $0.bucket == activeBucket }.count
        let shown = visibleStreams.count
        if total > shown { return "Streams · \(activeBucket) · \(shown) of \(total)" }
        return "Streams · \(activeBucket) · \(total)"
    }

    private func streamRow(_ s: TorrentStream) -> some View {
        let have = s.isDownloaded(in: downloaded)
        let playable = have || s.httpURL != nil || s.externalURL != nil
        return HStack(spacing: 12) {
            Chip(label: s.bucket, selected: have, hitTarget: false)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.releaseName).font(.headline).foregroundStyle(W.text).lineLimit(2)
                Text(streamMeta(s)).font(.subheadline).foregroundStyle(W.dim).lineLimit(1)
            }
            Spacer(minLength: 8)
            Image(systemName: playable ? "play.fill" : "arrow.down.circle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(have ? W.accent : W.dim)
        }
        .card(radius: 12, padding: 10)
    }

    private func streamMeta(_ s: TorrentStream) -> String {
        if s.isDownloaded(in: downloaded) {
            var parts = ["Ready · play now", "On coach"]
            if let size = s.size { parts.append(size) }
            return parts.joined(separator: " · ")
        }
        var parts = ["\(s.seeders) seeders"]
        if s.quality != s.bucket && s.quality != "Other" { parts.append(s.quality) }
        if let size = s.size { parts.append(size) }
        if let source = s.source { parts.append(source) }
        return parts.joined(separator: " · ")
    }

    private func playHash(_ stream: TorrentStream, cached: Bool) {
        Haptics.light()
        prepareTask?.cancel()
        playingTrailer = nil
        let movie = m ?? movie
        guard let hash = stream.infoHash?.lowercased() else { return }
        store.recordStreamInitiation(movie: movie, stream: stream, onCoach: cached)
        if cached {
            streamNote = "Opening stream…"
            prepareTask = Task { @MainActor in
                let url = await StreamHost.resolvePlayURL(infoHash: hash)
                guard !Task.isCancelled else { return }
                streamNote = nil
                playingStream = IdentifiableURL(url: url)
                downloaded.insert(hash)
                store.markPlaybackStream(infoHash: hash, status: .ready, onCoach: true)
            }
            return
        }
        streamNote = "Preparing on coach…"
        prepareTask = Task { @MainActor in
            do {
                let url = try await StreamHost.prepare(
                    infoHash: hash,
                    fileIdx: stream.fileIdx,
                    trackers: stream.trackers
                ) { note in
                    streamNote = note
                }
                guard !Task.isCancelled else { return }
                streamNote = nil
                playingStream = IdentifiableURL(url: url)
                downloaded.insert(hash)
                store.markPlaybackStream(infoHash: hash, status: .ready, onCoach: true)
            } catch is CancellationError {
                streamNote = nil
            } catch {
                guard !Task.isCancelled else { return }
                streamNote = nil
                store.markPlaybackStream(infoHash: hash, status: .failed)
                store.showToast(error.localizedDescription, .error)
            }
        }
    }

    private func openStream(_ s: TorrentStream) {
        if s.infoHash != nil {
            playHash(s, cached: s.isDownloaded(in: downloaded))
            return
        }
        Haptics.light()
        prepareTask?.cancel()
        prepareTask = nil
        streamNote = nil
        let movie = m ?? movie
        store.recordStreamInitiation(movie: movie, stream: s, onCoach: false)
        if let url = s.httpURL {
            playingTrailer = nil
            playingStream = IdentifiableURL(url: url)
            return
        }
        if let url = s.externalURL {
            safariURL = IdentifiableURL(url: url)
            return
        }
        guard let magnet = s.magnetURL else { return }
        UIApplication.shared.open(magnet, options: [:]) { opened in
            if opened { return }
            Task { @MainActor in
                UIPasteboard.general.string = magnet.absoluteString
                store.showToast("No torrent app installed. Magnet link copied.", .warn)
            }
        }
    }

    /// Extra trailers and teasers; tapping one plays it in the hero.
    @ViewBuilder
    private func trailersRow(_ m: Movie) -> some View {
        if m.trailers.count > 1 {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel(text: "Trailers")
                Carousel(items: m.trailers, id: \.videoKey) { t in
                    Button {
                        Haptics.light()
                        withAnimation(.easeInOut(duration: 0.25)) { playingTrailer = t }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            AsyncImage(url: URL(string: "https://i.ytimg.com/vi/\(t.videoKey)/mqdefault.jpg")) { $0.resizable().scaledToFill() } placeholder: { W.card }
                                .frame(width: 176, height: 99)
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay {
                                    Image(systemName: playingTrailer == t ? "speaker.wave.2.fill" : "play.circle.fill")
                                        .font(.title).foregroundStyle(.white).shadow(radius: 4)
                                }
                            Text(t.title).font(.footnote.weight(.semibold)).foregroundStyle(W.text).lineLimit(1)
                        }
                        .frame(width: 176)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Play \(t.title)")
                    .accessibilityIdentifier("trailer-\(t.videoKey)")
                }
            }
        }
    }
}

/// New-review and edit-review sheet (ReviewModal.jsx).
struct ReviewSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let movie: Movie
    let existing: UserReview?
    @State private var rating = 0
    @State private var text = ""
    @State private var error: String?
    @State private var submitted = false
    @FocusState private var focused: Bool

    var body: some View {
        ScrollView { content }
            .scrollDismissesKeyboard(.interactively)
            .background(W.bg)
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 16) {
            if submitted {
                VStack(spacing: 8) {
                    Text(existing == nil ? "Review Posted!" : "Review Updated").font(.headline).foregroundStyle(W.text)
                }
                .frame(maxWidth: .infinity)
                .containerRelativeFrame(.vertical)
            } else {
                HStack {
                    Text(existing == nil ? "Write Review" : "Edit Review").font(.headline).foregroundStyle(W.text)
                    Spacer()
                    Button { dismiss() } label: { Text("Close").font(.subheadline).foregroundStyle(W.dim) }.hitArea()
                }
                HStack(spacing: 12) {
                    PosterView(url: movie.posterURL, title: movie.title, width: 40, height: 56, radius: 6)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(movie.title).font(.headline).foregroundStyle(W.text)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 4) {
                        ForEach(1...10, id: \.self) { n in
                            Button { Haptics.light(); rating = n } label: {
                                Text("\(n)").font(.subheadline.weight(.semibold))
                                    .foregroundStyle(n <= rating ? .white : W.dim)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(n <= rating ? W.gold : W.card))
                                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(n <= rating ? W.gold : W.border))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("rating-\(n)")
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    TextEditor(text: $text)
                        .focused($focused)
                        .scrollContentBackground(.hidden)
                        .font(.body).foregroundStyle(W.text)
                        .frame(minHeight: 120)
                        .card(radius: 12, padding: 8)
                        .overlay(alignment: .topLeading) {
                            if text.isEmpty { Text("What did you think? Be honest...").font(.body).foregroundStyle(W.dim).padding(16).allowsHitTesting(false) }
                        }
                        .onChange(of: text) { _, v in if v.count > 500 { text = String(v.prefix(500)) }; error = nil }
                        .accessibilityIdentifier("review-text")
                }
                if let e = error { Text(e).font(.subheadline).foregroundStyle(W.accent) }
                RatedButton(title: existing == nil ? "Post Review" : "Save Changes", style: rating > 0 && !text.trimmingCharacters(in: .whitespaces).isEmpty ? .accent : .outline, action: submit)
                    .opacity(rating > 0 && !text.trimmingCharacters(in: .whitespaces).isEmpty ? 1 : 0.5)
                    .accessibilityIdentifier("review-submit")
            }
        }
        .padding(20)
        .background(W.bg)
        .onAppear {
            if let e = existing { rating = e.rating; text = e.text }
        }
    }

    private func submit() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard rating > 0, !t.isEmpty else { return }
        if Profanity.check(t) != nil { error = "Review contains inappropriate language. Please revise it."; return }
        if let e = existing {
            store.editReview(e, text: t, rating: rating)
            store.showToast("Review updated")
        } else {
            store.submitReview(movie: movie, rating: rating, text: t)
        }
        Haptics.success()
        withAnimation { submitted = true }
        Task { try? await Task.sleep(for: .seconds(1.1)); dismiss() }
    }
}

