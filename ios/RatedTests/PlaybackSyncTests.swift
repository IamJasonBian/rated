import XCTest
@testable import Rated

final class PlaybackSyncTests: XCTestCase {
    private let h1 = String(repeating: "a", count: 40)
    private let h2 = String(repeating: "b", count: 40)
    private let h3 = String(repeating: "c", count: 40)

    private func local(_ hash: String, movie: String = "tmdb-1", title: String = "Heat") -> StreamPlayback {
        var pb = StreamPlayback(movie: Movie(id: movie, title: title), startedAt: Date(timeIntervalSince1970: 50))
        pb.streams = [PlaybackStream(infoHash: hash, releaseName: "\(title).mkv", bucket: "1080p", quality: "1080p",
                                     status: .preparing, onCoach: false, initiatedAt: Date(timeIntervalSince1970: 50))]
        return pb
    }

    private func server(_ hash: String, movie: String = "tmdb-1", title: String = "Heat", at: Double = 100) -> APIPlayback {
        APIPlayback(playback: local(hash, movie: movie, title: title), stream: local(hash, movie: movie, title: title).streams[0], startedAt: at)
    }

    func testServerRowMissingLocallyIsAddedAndGroupedByMovie() {
        let r = PlaybackSync.merge(local: [], server: [server(h1, at: 100), server(h2, at: 200), server(h3, movie: "tmdb-2", title: "Ronin", at: 150)])
        XCTAssertEqual(r.merged.map(\.movieId), ["tmdb-1", "tmdb-2"])
        XCTAssertEqual(r.merged.first { $0.movieId == "tmdb-1" }?.streams.count, 2)
        XCTAssertEqual(r.merged.first { $0.movieId == "tmdb-2" }?.movieTitle, "Ronin")
        XCTAssertTrue(r.upload.isEmpty)
    }

    func testLocalRowMissingOnServerIsUploaded() {
        let r = PlaybackSync.merge(local: [local(h1)], server: [])
        XCTAssertEqual(r.upload.map(\.info_hash), [h1])
        XCTAssertEqual(r.upload.first?.started_at, 50)
        XCTAssertEqual(r.merged.count, 1)
    }

    func testSharedRowsAreNeitherDuplicatedNorUploaded() {
        let r = PlaybackSync.merge(local: [local(h1)], server: [server(h1, at: 999)])
        XCTAssertEqual(r.merged.flatMap(\.streams).count, 1)
        XCTAssertTrue(r.upload.isEmpty)
    }

    func testHashMatchIsCaseInsensitive() {
        let r = PlaybackSync.merge(local: [local(h1)], server: [server(h1.uppercased())])
        XCTAssertEqual(r.merged.flatMap(\.streams).count, 1)
        XCTAssertTrue(r.upload.isEmpty)
    }

    func testBackfillOnlyMarksOwnRowsAndNeverInsertsUnknownReadyStreams() {
        let ready = [StreamHost.ReadyStream(id: h1, name: "Heat.mkv"), StreamHost.ReadyStream(id: h2, name: "Someone.Elses.Movie.mkv")]
        let rows = StreamPlaybackBackfill.reconciling([local(h1)], ready: ready)
        XCTAssertEqual(rows?.count, 1)
        XCTAssertEqual(rows?[0].streams.map { $0.infoHash }, [h1])
        XCTAssertEqual(rows?[0].streams[0].status, .ready)
        XCTAssertTrue(rows?[0].streams[0].onCoach ?? false)
    }

    func testBackfillWithNoOwnRowsStaysEmpty() {
        XCTAssertNil(StreamPlaybackBackfill.reconciling([], ready: [StreamHost.ReadyStream(id: h2, name: "x.mkv")]))
    }

    private func playable(_ hash: String) -> StreamPlayback {
        var pb = local(hash)
        pb.streams[0].status = .ready
        pb.streams[0].onCoach = true
        return pb
    }

    func testPlayableRowLosesPlayWhenCoachNoLongerHasTheFile() {
        let rows = StreamPlaybackBackfill.reconciling([playable(h1)], ready: [StreamHost.ReadyStream(id: h2, name: "x.mkv")])
        XCTAssertEqual(rows?[0].streams[0].status, .offCoach)
        XCTAssertEqual(rows?[0].streams[0].onCoach, false)
    }

    func testRowCachedOnPhoneKeepsPlayWhenCoachNoLongerHasTheFile() {
        XCTAssertNil(StreamPlaybackBackfill.reconciling([playable(h1)], ready: [], cachedOnPhone: [h1]))
    }

    func testPreparingRowIsLeftAloneWhenCoachDoesNotHaveItYet() {
        XCTAssertNil(StreamPlaybackBackfill.reconciling([local(h1)], ready: []))
    }

    func testOffCoachRowBecomesPlayableWhenCoachHasItAgain() {
        var pb = playable(h1)
        pb.streams[0].status = .offCoach
        pb.streams[0].onCoach = false
        let rows = StreamPlaybackBackfill.reconciling([pb], ready: [StreamHost.ReadyStream(id: h1, name: "x.mkv")])
        XCTAssertEqual(rows?[0].streams[0].status, .ready)
    }
}
