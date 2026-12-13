import Foundation

// Port of build/src/lib/api.js. Bearer token goes in the Authorization header;
// network/non-2xx failures return nil (callers show an honest empty state) except
// 401/403, which surface as `APIError.unauthorized` so auth flows can react.

enum APIError: Error, LocalizedError {
    case unauthorized(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized(let m), .server(let m): m
        }
    }
}

/// One stream the user started, as stored per user on the server.
struct APIPlayback: Codable, Equatable {
    var info_hash: String
    var movie_id: String
    var movie_title: String
    var poster_url: String?
    var imdb_id: String?
    var release_name: String
    var quality: String
    var bucket: String
    var size: String?
    var file_idx: Int?
    var started_at: Double

    init(playback: StreamPlayback, stream: PlaybackStream, startedAt: Double? = nil) {
        info_hash = (stream.infoHash ?? stream.id).lowercased()
        movie_id = playback.movieId
        movie_title = playback.movieTitle
        poster_url = playback.posterURL
        imdb_id = playback.imdbId
        release_name = stream.releaseName
        quality = stream.quality
        bucket = stream.bucket
        size = stream.size
        file_idx = stream.fileIdx
        started_at = startedAt ?? stream.initiatedAt.timeIntervalSince1970
    }
}

// MARK: - Response shapes (only the fields the app reads)

struct APIUser: Decodable {
    var user_id: String
    var name: String?
    var email: String?
    var username: String?
}

struct LoginResponse: Decodable {
    var user: APIUser
    var session_token: String
    var expires_at: Double?
    var user_id: String
    var username: String?
}

struct APIMovieRef: Decodable {
    var movie_id: String
    var title: String?
    var genre: String?
    var poster_url: String?
    var year: Int?
}

struct APIRanking: Decodable {
    var movie: APIMovieRef?
    var score: Double?
    var ranked_at: Double?
}

struct APIReview: Decodable {
    var movie_id: String
    var rating: Int
    var text: String
    var created_at: Double?
    var edited: Bool?
}

/// One row of the public `/movies/{id}/reviews` list.
struct APIMovieReview: Decodable, Hashable {
    var user_id: String
    var rating: Int
    var text: String
    var username: String?
}

struct APIUsernameCheck: Decodable { var available: Bool }
struct APITopMovie: Decodable { var movie: APIMovieRef; var avg_score: Double }
struct APIRecommendation: Decodable { var movie: APIMovieRef; var predicted: Double; var because: [String]; var reason: String }
struct Empty: Decodable {}

/// `GET /users/{id}/home`: an ordered list of rails. `kind` stays a raw string so a
/// rail type this build doesn't know decodes fine and is skipped by the caller.
struct APIHome: Decodable {
    var seed: String?
    var rails: [APIRail]
}

struct APIRail: Decodable {
    var id: String
    var title: String
    var kind: String
    var items: [APIRailItem]

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        kind = try c.decode(String.self, forKey: .kind)
        // A rail kind this build doesn't know may carry items of another shape.
        items = (try? c.decodeIfPresent([APIRailItem].self, forKey: .items)) ?? []
    }

    private enum CodingKeys: String, CodingKey { case id, title, kind, items }
}

struct APIRailItem: Decodable {
    var movie: APIMovieRef
    var because: APIBecause?
}

struct APIBecause: Decodable {
    var kind: String?
    var text: String
}

struct MovieMeta: Encodable {
    var title: String
    var genre: String?
    var poster_url: String?
    var year: Int?

    init(_ m: Movie) {
        title = m.title
        genre = m.genres.first
        poster_url = m.posterURL
        year = m.releaseYear
    }
}

final class APIClient: @unchecked Sendable {
    static let shared = APIClient()
    static let baseOverrideKey = "rated.apiBase"

    /// Resolution order: `-rated.apiBase <url>` launch arg / Settings → Developer
    /// override (both land in UserDefaults), then the per-config Info.plist value.
    var baseURL: String {
        if let o = UserDefaults.standard.string(forKey: Self.baseOverrideKey), !o.isEmpty { return o }
        return (Bundle.main.object(forInfoDictionaryKey: "RatedAPIBase") as? String) ?? "http://localhost:8010"
    }

    /// Internal so tests can swap in a stubbed session.
    var session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 8
        return URLSession(configuration: c)
    }()

    private func send(_ method: String, _ path: String, body: Encodable? = nil, token: String? = nil) async throws -> Data {
        guard let url = URL(string: baseURL + path) else { throw APIError.server("Bad URL") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let body { req.httpBody = try JSONEncoder().encode(AnyEncodable(body)) }
        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? String
            let msg = detail ?? "HTTP \(status)"
            if status == 401 || status == 403 { throw APIError.unauthorized(msg) }
            throw APIError.server(msg)
        }
        return data
    }

    /// Fire a request and decode, returning nil on any non-auth failure.
    func call<T: Decodable>(_ method: String, _ path: String, body: Encodable? = nil, token: String? = nil, as: T.Type = T.self) async -> T? {
        do {
            let data = try await send(method, path, body: body, token: token)
            if T.self == Empty.self { return Empty() as? T }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            #if DEBUG
            print("[API] \(method) \(path) → \(error.localizedDescription)")
            #endif
            return nil
        }
    }

    /// Raw GET for the TMDB proxy, whose bodies are TMDB's verbatim JSON.
    func raw(_ path: String) async -> Data? {
        try? await send("GET", path)
    }

    private func esc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(.init(charactersIn: "/"))) ?? s
    }

    // MARK: Auth

    /// Login that surfaces the backend's error detail (api.js loginRaw).
    func login(idToken: String) async -> Result<LoginResponse, Error> {
        struct Body: Encodable { var id_token: String }
        do {
            let data = try await send("POST", "/auth/login", body: Body(id_token: idToken))
            return .success(try JSONDecoder().decode(LoginResponse.self, from: data))
        } catch {
            return .failure(error)
        }
    }

    func checkUsername(_ u: String) async -> Bool? {
        await call("GET", "/auth/username/check/\(esc(u))", as: APIUsernameCheck.self)?.available
    }

    func setUsername(_ u: String, token: String) async throws {
        struct Body: Encodable { var username: String }
        _ = try await send("POST", "/auth/username", body: Body(username: u), token: token)
    }

    // MARK: Rankings

    func rankings(_ uid: String, token: String) async -> [APIRanking]? {
        await call("GET", "/users/\(uid)/rankings", token: token)
    }

    func addRanking(_ uid: String, movie: Movie, score: Int, token: String) async -> Bool {
        struct Body: Encodable { var movie_id: String; var score: Int; var movie_meta: MovieMeta }
        return await call("POST", "/users/\(uid)/rankings", body: Body(movie_id: movie.id, score: score, movie_meta: MovieMeta(movie)), token: token, as: Empty.self) != nil
    }

    func recordPairwise(_ uid: String, winner: String, loser: String, token: String) async {
        struct Body: Encodable { var winner_movie_id: String; var loser_movie_id: String }
        _ = await call("POST", "/users/\(uid)/pairwise", body: Body(winner_movie_id: winner, loser_movie_id: loser), token: token, as: Empty.self)
    }

    // MARK: Catalog

    func movies(q: String? = nil) async -> [APIMovieRef]? {
        let enc = q.map { "?q=" + ($0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0) } ?? ""
        return await call("GET", "/movies\(enc)")
    }

    func movies(ids: [String]) async -> [APIMovieRef]? {
        guard !ids.isEmpty else { return [] }
        let qs = ids.prefix(100)
            .map { $0.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? $0 }
            .joined(separator: ",")
        return await call("GET", "/movies?ids=\(qs)")
    }

    func movie(_ id: String) async -> APIMovieRef? { await call("GET", "/movies/\(esc(id))") }

    func topMovies(n: Int = 20) async -> [APITopMovie]? { await call("GET", "/movies/top?n=\(n)") }
    func home(_ uid: String) async -> APIHome? { await call("GET", "/users/\(uid)/home") }
    func recommendations(_ uid: String, n: Int = 10) async -> [APIRecommendation]? { await call("GET", "/users/\(uid)/recommendations?n=\(n)") }

    // MARK: Saved / watchlist / reviews

    func saved(_ uid: String, token: String) async -> [String]? { await call("GET", "/users/\(uid)/saved", token: token) }

    func setSaved(_ uid: String, movie: Movie, on: Bool, token: String) async -> Bool {
        struct Body: Encodable { var movie_id: String; var movie_meta: MovieMeta }
        if on { return await call("POST", "/users/\(uid)/saved", body: Body(movie_id: movie.id, movie_meta: MovieMeta(movie)), token: token, as: Empty.self) != nil }
        return await call("DELETE", "/users/\(uid)/saved/\(movie.id)", token: token, as: Empty.self) != nil
    }

    // MARK: Playbacks

    func playbacks(_ uid: String, token: String) async -> [APIPlayback]? {
        struct Wrapper: Decodable { var playbacks: [APIPlayback] }
        return await call("GET", "/users/\(uid)/playbacks", token: token, as: Wrapper.self)?.playbacks
    }

    func putPlayback(_ uid: String, _ row: APIPlayback, token: String) async -> Bool {
        await call("PUT", "/users/\(uid)/playbacks/\(row.info_hash)", body: row, token: token, as: Empty.self) != nil
    }

    func deletePlayback(_ uid: String, infoHash: String, token: String) async -> Bool {
        await call("DELETE", "/users/\(uid)/playbacks/\(infoHash)", token: token, as: Empty.self) != nil
    }

    func clearPlaybacks(_ uid: String, token: String) async -> Bool {
        await call("DELETE", "/users/\(uid)/playbacks", token: token, as: Empty.self) != nil
    }

    func movieReviews(_ movieId: String) async -> [APIMovieReview]? { await call("GET", "/movies/\(movieId)/reviews") }
    func reviews(_ uid: String, token: String) async -> [APIReview]? { await call("GET", "/users/\(uid)/reviews", token: token) }

    func submitReview(_ uid: String, movie: Movie, rating: Int, text: String, token: String) async -> Bool {
        struct Body: Encodable { var movie_id: String; var rating: Int; var text: String; var movie_meta: MovieMeta }
        return await call("POST", "/users/\(uid)/reviews", body: Body(movie_id: movie.id, rating: rating, text: text, movie_meta: MovieMeta(movie)), token: token, as: Empty.self) != nil
    }

    func deleteReview(_ uid: String, movieId: String, token: String) async -> Bool {
        await call("DELETE", "/users/\(uid)/reviews/\(movieId)", token: token, as: Empty.self) != nil
    }

    // MARK: Account

    func updateProfile(_ uid: String, fields: [String: String], token: String) async -> Bool {
        await call("PATCH", "/users/\(uid)", body: fields, token: token, as: Empty.self) != nil
    }

    func deleteAccount(_ uid: String, token: String) async {
        _ = await call("DELETE", "/users/\(uid)", token: token, as: Empty.self)
    }

    func ping() async -> Bool { await raw("/movies/top") != nil }
}

/// Type-erased box so `send` can take any Encodable body.
private struct AnyEncodable: Encodable {
    let value: Encodable
    init(_ value: Encodable) { self.value = value }
    func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
}
