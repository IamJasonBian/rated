import Foundation

struct CastMember: Codable, Hashable {
    var name: String
    var character: String?
    var profileURL: String?
}

struct Trailer: Codable, Hashable {
    var title: String
    var videoKey: String
    var isPrimary: Bool
}

// One movie shape, mirroring the web's movie objects (tmdb.js mapTmdbMovie).
// Equality is by id so sets/selection stay stable
// when a stub is later enriched with TMDB detail.
struct Movie: Identifiable, Codable {
    var id: String
    var tmdbId: Int?
    var imdbId: String?
    var title: String
    var originalTitle: String?
    var releaseYear: Int?
    var runtimeMinutes: Int?
    var synopsis: String = ""
    var originalLanguage: String?
    var isInternational: Bool = false
    var posterURL: String?
    var backdropURL: String?
    var genres: [String] = []
    var directors: [String] = []
    var cast: [CastMember] = []
    var trailers: [Trailer] = []
    var avgUserRating: Double?
    var trendingRank: Int?

    var primaryTrailer: Trailer? { trailers.first(where: \.isPrimary) ?? trailers.first }

    var runtimeLabel: String? {
        guard let m = runtimeMinutes, m > 0 else { return nil }
        return "\(m / 60)h \(m % 60)m"
    }
}

extension Movie: Hashable {
    static func == (a: Movie, b: Movie) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct UserReview: Identifiable, Codable, Hashable {
    // ts doubles as the stable local id (the backend keys reviews by
    // user_id + movie_id), same convention as App.jsx userReviews.
    var ts: Date
    var movieId: String
    var movieTitle: String
    var rating: Int
    var text: String
    var edited: Bool = false
    var id: Date { ts }
}

struct Toast: Equatable {
    enum Tone { case ok, error, warn }
    var message: String
    var tone: Tone
    var id = UUID()
}

/// Pure helpers for migrating/backfilling Profile playbacks (not MainActor-bound).
enum StreamPlaybackBackfill {
    static func prioritizeCrazyRichAsians(_ rows: [StreamPlayback]) -> [StreamPlayback] {
        let cra = rows.filter { $0.movieId == "tmdb-455207" || $0.imdbId == "tt3104988" }
        let rest = rows.filter { $0.movieId != "tmdb-455207" && $0.imdbId != "tt3104988" }
        return cra + rest
    }

    /// Reconcile the user's own rows with the coach index. A row whose hash is ready
    /// becomes ready/onCoach. A row marked playable whose hash is gone becomes offCoach,
    /// unless the file is cached on this phone. Never adds rows. Returns nil when nothing changed.
    static func reconciling(_ rows: [StreamPlayback], ready: [StreamHost.ReadyStream], cachedOnPhone: Set<String> = []) -> [StreamPlayback]? {
        let readyHashes = Set(ready.map(\.id))
        var out = rows
        var changed = false
        for i in out.indices {
            for j in out[i].streams.indices {
                guard let hash = out[i].streams[j].infoHash?.lowercased() else { continue }
                let row = out[i].streams[j]
                if readyHashes.contains(hash) {
                    guard row.status != .ready || !row.onCoach else { continue }
                    out[i].streams[j].status = .ready
                    out[i].streams[j].onCoach = true
                    changed = true
                } else if (row.status == .ready || row.onCoach) && !cachedOnPhone.contains(hash) {
                    out[i].streams[j].status = .offCoach
                    out[i].streams[j].onCoach = false
                    changed = true
                }
            }
        }
        return changed ? out : nil
    }

    /// Legacy flat finds → playbacks. Only keeps rows that were already on coach.
    static func playbacks(fromLegacyFoundStreams data: Data) -> [StreamPlayback] {
        struct LegacyFound: Decodable {
            var id: String
            var movieId: String
            var movieTitle: String
            var posterURL: String?
            var imdbId: String?
            var infoHash: String?
            var releaseName: String
            var bucket: String
            var quality: String
            var size: String?
            var seeders: Int
            var fileIdx: Int?
            var trackers: [String]?
            var foundAt: Double?
            var onCoach: Bool?
        }
        guard let found = try? JSONDecoder().decode([LegacyFound].self, from: data) else { return [] }
        let keep = found.filter { $0.onCoach == true }
        var byMovie: [String: StreamPlayback] = [:]
        var order: [String] = []
        for item in keep {
            let movie = Movie(
                id: item.movieId,
                imdbId: item.imdbId,
                title: item.movieTitle,
                posterURL: item.posterURL
            )
            var playback = byMovie[item.movieId] ?? StreamPlayback(
                movie: movie,
                startedAt: item.foundAt.map { Date(timeIntervalSinceReferenceDate: $0) } ?? .now
            )
            playback.movieTitle = item.movieTitle
            playback.posterURL = item.posterURL ?? playback.posterURL
            playback.imdbId = item.imdbId ?? playback.imdbId
            let hash = (item.infoHash ?? item.id).lowercased()
            var row = PlaybackStream(
                infoHash: hash,
                releaseName: item.releaseName,
                bucket: item.bucket,
                quality: item.quality,
                fileIdx: item.fileIdx,
                status: .ready,
                onCoach: true,
                initiatedAt: item.foundAt.map { Date(timeIntervalSinceReferenceDate: $0) } ?? .now
            )
            row.size = item.size
            row.seeders = item.seeders
            row.trackers = item.trackers ?? []
            if !playback.streams.contains(where: { $0.id == row.id }) {
                playback.streams.append(row)
            }
            if byMovie[item.movieId] == nil { order.append(item.movieId) }
            byMovie[item.movieId] = playback
        }
        return prioritizeCrazyRichAsians(order.compactMap { byMovie[$0] })
    }
}

/// Merges the device's playbacks with the user's server rows (one row per info hash).
enum PlaybackSync {
    /// Server rows missing locally are added (grouped by movie); local streams the
    /// server lacks come back in `upload`. Local streams without an info hash stay local-only.
    static func merge(local: [StreamPlayback], server: [APIPlayback]) -> (merged: [StreamPlayback], upload: [APIPlayback]) {
        let localHashes = Set(local.flatMap { $0.streams.compactMap { $0.infoHash?.lowercased() } })
        let serverHashes = Set(server.map { $0.info_hash.lowercased() })

        var merged = local
        var added = false
        for row in server.sorted(by: { $0.started_at > $1.started_at }) where !localHashes.contains(row.info_hash.lowercased()) {
            let started = Date(timeIntervalSince1970: row.started_at)
            var stream = PlaybackStream(
                infoHash: row.info_hash, releaseName: row.release_name, bucket: row.bucket,
                quality: row.quality, fileIdx: row.file_idx, status: .preparing, onCoach: false,
                initiatedAt: started
            )
            stream.size = row.size
            if let idx = merged.firstIndex(where: { $0.movieId == row.movie_id }) {
                merged[idx].streams.append(stream)
                merged[idx].startedAt = max(merged[idx].startedAt, started)
            } else {
                var pb = StreamPlayback(
                    movie: Movie(id: row.movie_id, imdbId: row.imdb_id, title: row.movie_title, posterURL: row.poster_url),
                    startedAt: started
                )
                pb.streams = [stream]
                merged.append(pb)
            }
            added = true
        }
        if added { merged.sort { $0.startedAt > $1.startedAt } }

        let upload = local.flatMap { pb in
            pb.streams.compactMap { s -> APIPlayback? in
                guard let hash = s.infoHash?.lowercased(), !serverHashes.contains(hash) else { return nil }
                return APIPlayback(playback: pb, stream: s)
            }
        }
        return (merged, upload)
    }
}

/// One playback the user started for a movie. Stream rows are only added when
/// they initiate prepare/play — not when Torrentio results are merely listed.
struct StreamPlayback: Identifiable, Codable, Hashable {
    var id: UUID
    var movieId: String
    var movieTitle: String
    var posterURL: String?
    var imdbId: String?
    var startedAt: Date
    var streams: [PlaybackStream]

    init(movie: Movie, startedAt: Date = .now) {
        id = UUID()
        movieId = movie.id
        movieTitle = movie.title
        posterURL = movie.posterURL
        imdbId = movie.imdbId
        self.startedAt = startedAt
        streams = []
    }
}

/// A stream row inside a playback — created when the user taps to play/prepare.
struct PlaybackStream: Identifiable, Codable, Hashable {
    /// offCoach: was playable, but coach no longer has the file (cleanup archived it).
    enum Status: String, Codable { case preparing, ready, failed, offCoach }

    var id: String
    var infoHash: String?
    var releaseName: String
    var bucket: String
    var quality: String
    var size: String?
    var seeders: Int
    var fileIdx: Int?
    var trackers: [String]
    var initiatedAt: Date
    var status: Status
    var onCoach: Bool

    init(stream: TorrentStream, status: Status, onCoach: Bool, initiatedAt: Date = .now) {
        id = stream.id
        infoHash = stream.infoHash
        releaseName = stream.releaseName
        bucket = stream.bucket
        quality = stream.quality
        size = stream.size
        seeders = stream.seeders
        fileIdx = stream.fileIdx
        trackers = stream.trackers
        self.initiatedAt = initiatedAt
        self.status = status
        self.onCoach = onCoach
    }

    /// Coach-ready row when we only have an info hash + release name (backfill).
    init(
        infoHash: String,
        releaseName: String,
        bucket: String,
        quality: String,
        fileIdx: Int? = 0,
        status: Status = .ready,
        onCoach: Bool = true,
        initiatedAt: Date = .now
    ) {
        let hash = infoHash.lowercased()
        id = "\(hash):\(fileIdx ?? 0)"
        self.infoHash = hash
        self.releaseName = releaseName
        self.bucket = bucket
        self.quality = quality
        size = nil
        seeders = 0
        self.fileIdx = fileIdx
        trackers = []
        self.initiatedAt = initiatedAt
        self.status = status
        self.onCoach = onCoach
    }
}
