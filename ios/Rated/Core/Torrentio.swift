import Foundation

/// Public Torrentio addon. `GET /stream/movie/{imdbId}.json` returns torrent
/// streams (an info hash, not a file URL) unless the addon URL is configured
/// with a debrid key.
enum Torrentio {
    static func streams(imdbId: String) async -> [TorrentStream]? {
        let id = imdbId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard id.range(of: #"^tt\d+$"#, options: .regularExpression) != nil,
              let url = URL(string: "https://torrentio.strem.fun/stream/movie/\(id).json") else { return [] }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        req.setValue("Rated/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            return TorrentStream.parse(data)
        } catch {
            return nil
        }
    }
}

struct TorrentStream: Identifiable, Hashable {
    var id: String
    /// Second line of the addon `name`, e.g. "1080p" or "4k HDR".
    var quality: String
    /// Coarse filter bucket: 4K, 1080p, 720p, or SD.
    var bucket: String
    var releaseName: String
    var seeders: Int
    var size: String?
    var source: String?
    var infoHash: String?
    var fileIdx: Int?
    var httpURL: URL?
    var externalURL: URL?
    var trackers: [String]

    var magnetURL: URL? {
        guard let infoHash else { return nil }
        let name = releaseName.addingPercentEncoding(withAllowedCharacters: .magnetQuery) ?? releaseName
        var link = "magnet:?xt=urn:btih:\(infoHash)&dn=\(name)"
        for tracker in trackers.prefix(5) {
            guard let enc = tracker.addingPercentEncoding(withAllowedCharacters: .magnetQuery) else { continue }
            link += "&tr=\(enc)"
        }
        return URL(string: link)
    }

    /// nil when the payload is not Torrentio JSON. An empty `streams` array is a real result.
    static func parse(_ data: Data) -> [TorrentStream]? {
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else { return nil }
        var best: [String: TorrentStream] = [:]
        var order: [String] = []
        for item in payload.streams {
            guard let stream = TorrentStream(item) else { continue }
            if let existing = best[stream.id] {
                if stream.seeders > existing.seeders { best[stream.id] = stream }
            } else {
                best[stream.id] = stream
                order.append(stream.id)
            }
        }
        return order.compactMap { best[$0] }
    }

    /// Streams already downloaded on coach first, then by seeders.
    static func ranked(_ streams: [TorrentStream], downloaded: Set<String>) -> [TorrentStream] {
        streams.sorted { l, r in
            let lHave = l.isDownloaded(in: downloaded), rHave = r.isDownloaded(in: downloaded)
            if lHave != rHave { return lHave }
            return l.seeders > r.seeders
        }
    }

    func isDownloaded(in downloaded: Set<String>) -> Bool {
        infoHash.map(downloaded.contains) ?? false
    }

    static func bucket(for quality: String) -> String {
        let s = quality.lowercased()
        if s.contains("4320") || s.contains("2160") || s.contains("4k") || s.contains("uhd") { return "4K" }
        if s.contains("1080") { return "1080p" }
        if s.contains("720") { return "720p" }
        return "SD"
    }
}

private extension TorrentStream {
    init?(_ item: Payload.Item) {
        let http = item.url.flatMap { URL(string: $0) }
        let external = item.externalUrl.flatMap { URL(string: $0) }
        let hash = item.infoHash.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let usableHash = hash.flatMap { Self.isHash($0) ? $0 : nil }
        if let http {
            id = "url:\(http.absoluteString)"
        } else if let usableHash {
            id = "\(usableHash):\(item.fileIdx ?? 0)"
        } else if let external {
            id = "ext:\(external.absoluteString)"
        } else {
            return nil
        }
        let nameLines = (item.name ?? "").components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        quality = nameLines.dropFirst().joined(separator: " ").nilIfEmpty ?? "Other"
        bucket = Self.bucket(for: quality)
        let title = item.title ?? ""
        let titleLines = title.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let release = titleLines.first { !$0.contains("👤") && !$0.contains("💾") }
        releaseName = item.behaviorHints?.filename?.nilIfEmpty ?? release ?? "Stream"
        seeders = Int(Self.firstMatch(#"👤\s*([0-9]+)"#, in: title) ?? "") ?? 0
        size = Self.firstMatch(#"💾\s*([0-9]+(?:\.[0-9]+)?\s*[KMGT]i?B)"#, in: title)
        source = Self.firstMatch(#"⚙️\s*([^\n]+)"#, in: title)
        infoHash = usableHash
        fileIdx = item.fileIdx
        httpURL = http
        externalURL = external
        trackers = Self.trackers(from: item.sources)
    }

    static func isHash(_ value: String) -> Bool {
        value.range(of: #"^[a-f0-9]{40}$"#, options: .regularExpression) != nil
            || value.range(of: #"^[a-z2-7]{32}$"#, options: .regularExpression) != nil
    }

    static func trackers(from sources: [String]?) -> [String] {
        guard let sources else { return [] }
        return sources.compactMap { raw in
            let url = raw.hasPrefix("tracker:") ? String(raw.dropFirst("tracker:".count)) : raw
            guard url.hasPrefix("http://") || url.hasPrefix("https://") || url.hasPrefix("udp://") else { return nil }
            return url
        }
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = re.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let hit = Range(match.range(at: 1), in: text) else { return nil }
        let value = text[hit].trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}

private struct Payload: Decodable {
    var streams: [Item]
    struct Item: Decodable {
        var name: String?
        var title: String?
        var infoHash: String?
        var fileIdx: Int?
        var url: String?
        var externalUrl: String?
        var sources: [String]?
        var behaviorHints: Hints?
        struct Hints: Decodable { var filename: String? }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private extension CharacterSet {
    static let magnetQuery = urlQueryAllowed.subtracting(.init(charactersIn: "&+"))
}

/// Coach (ann-arbor, 100.83.52.15) runs streamd.
/// Control plane stays on the Funnel API; media bytes go direct to streamd on the
/// tailnet — Funnel is too slow for 1080p (~0.2–1 MB/s vs ~70 MB/s on-box).
enum StreamHost {
    static let base = URL(string: "https://queensborough-4.tail70b2c1.ts.net:8443")!
    /// Direct streamd on Tailscale (not Funnel /stream-files).
    static let playBase = URL(string: "http://100.83.52.15:8021")!

    struct Status: Decodable {
        var status: String
        var progress: Double
        var name: String?
        var error: String?
        var url: String?
    }

    enum Failure: LocalizedError {
        case badResponse
        case message(String)

        var errorDescription: String? {
            switch self {
            case .badResponse: "Coach didn't answer"
            case .message(let text): text
            }
        }
    }

    /// Direct streamd file URL for a ready hash (same path prepare returns).
    static func fileURL(infoHash: String) -> URL {
        // Chain components — a single "files/{hash}" segment can encode the slash.
        playBase
            .appendingPathComponent("files")
            .appendingPathComponent(infoHash.lowercased())
    }

    /// Funnel media proxy — slower than Tailscale, but reachable without phone-on-tailnet.
    static func funnelFileURL(infoHash: String) -> URL {
        base
            .appendingPathComponent("stream-files")
            .appendingPathComponent(infoHash.lowercased())
    }

    /// Which URL to play for the current route. AirPlay receivers fetch the media themselves, so a
    /// tailnet-only URL must become the public Funnel URL for the same hash while external playback is active.
    static func routedURL(current: URL, externalActive: Bool) -> URL {
        guard externalActive,
              current.host == playBase.host, current.port == playBase.port,
              current.pathComponents.dropLast().last == "files",
              Self.isHashLike(current.lastPathComponent) else { return current }
        return funnelFileURL(infoHash: current.lastPathComponent)
    }

    private static func isHashLike(_ s: String) -> Bool { !s.isEmpty && s.allSatisfy { $0.isHexDigit } }

    /// Local copy when the stream is cached; otherwise the network URL. Starts a download when caching is on.
    static func resolvePlayURL(infoHash: String) async -> URL {
        let hash = infoHash.lowercased()
        return await StreamCache.playURL(infoHash: hash) {
            let source = await reachableURL(infoHash: hash)
            if let source { await StreamCache.shared.noteStreamPlayed(infoHash: hash, source: source) }
            return source ?? fileURL(infoHash: hash)
        }
    }

    /// Prefer Tailscale streamd; fall back to Funnel when the phone can't reach coach. Nil when neither answers.
    static func reachableURL(infoHash: String) async -> URL? {
        let direct = fileURL(infoHash: infoHash)
        if await canRead(direct) { return direct }
        let funnel = funnelFileURL(infoHash: infoHash)
        if await canRead(funnel) { return funnel }
        return nil
    }

    static func canRead(_ url: URL) async -> Bool {
        var req = URLRequest(url: url)
        req.timeoutInterval = 2.5
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        guard let (_, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse else { return false }
        return (200..<300).contains(http.statusCode)
    }

    struct ReadyStream: Hashable {
        var id: String
        var name: String
    }

    /// Info hashes coach has fully downloaded. Prefers Funnel index; falls back to Tailscale streamd.
    static func downloaded() async -> Set<String> {
        Set((await readyStreams()).map(\.id))
    }

    /// Ready coach streams with release names (for Profile playback backfill).
    static func readyStreams() async -> [ReadyStream] {
        await readyIndex() ?? []
    }

    /// Like readyStreams, but nil when neither route returned a coach index.
    static func readyIndex() async -> [ReadyStream]? {
        if let rows = await readyStreams(from: base.appendingPathComponent("streams")) { return rows }
        return await readyStreams(from: playBase.appendingPathComponent("streams"))
    }

    private static func readyStreams(from url: URL) async -> [ReadyStream]? {
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["streams"] != nil else { return nil }
        return readyStreams(from: data)
    }

    static func readyHashes(from data: Data) -> Set<String> {
        Set(readyStreams(from: data).map(\.id))
    }

    static func readyStreams(from data: Data) -> [ReadyStream] {
        struct Index: Decodable {
            var streams: [Entry]
            struct Entry: Decodable {
                var id: String
                var status: String
                var name: String?
            }
        }
        guard let index = try? JSONDecoder().decode(Index.self, from: data) else { return [] }
        return index.streams.compactMap { entry in
            guard entry.status == "ready" else { return nil }
            return ReadyStream(id: entry.id.lowercased(), name: entry.name ?? entry.id)
        }
    }

    static func prepare(infoHash: String, fileIdx: Int?, trackers: [String] = [], onUpdate: @MainActor (String) -> Void) async throws -> URL {
        let hash = infoHash.lowercased()
        var req = URLRequest(url: base.appendingPathComponent("streams"))
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["info_hash": hash]
        if let fileIdx { body["file_idx"] = fileIdx }
        if !trackers.isEmpty { body["trackers"] = Array(trackers.prefix(8)) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw Failure.badResponse }
        if playURL(from: data, infoHash: hash) != nil { return await resolvePlayURL(infoHash: hash) }
        let deadline = Date().addingTimeInterval(8 * 60)
        while Date() < deadline {
            try Task.checkCancellation()
            try await Task.sleep(for: .seconds(1))
            try Task.checkCancellation()
            var poll = URLRequest(url: base.appendingPathComponent("streams/\(hash)"))
            poll.timeoutInterval = 15
            let (pdata, presp) = try await URLSession.shared.data(for: poll)
            guard let phttp = presp as? HTTPURLResponse, (200..<300).contains(phttp.statusCode) else { throw Failure.badResponse }
            let status = try JSONDecoder().decode(Status.self, from: pdata)
            let pct = Int((status.progress * 100).rounded())
            let label: String
            switch status.status {
            case "metadata": label = "Finding the file on coach…"
            case "processing": label = "Preparing playback on coach…"
            default: label = "Downloading on coach \(pct)%"
            }
            await onUpdate(label)
            if status.status == "failed" { throw Failure.message(status.error?.isEmpty == false ? status.error! : "Download failed") }
            if playURL(from: pdata, infoHash: hash) != nil { return await resolvePlayURL(infoHash: hash) }
        }
        throw Failure.message("Timed out waiting for coach")
    }

    /// Ready marker from streamd/Funnel JSON — caller should `resolvePlayURL` before AVPlayer.
    static func playURL(from data: Data, infoHash: String) -> URL? {
        guard let status = try? JSONDecoder().decode(Status.self, from: data),
              status.status == "ready" else { return nil }
        return fileURL(infoHash: infoHash)
    }
}
