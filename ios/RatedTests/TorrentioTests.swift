import XCTest
@testable import Rated

final class TorrentioTests: XCTestCase {
    func testParsesTorrentioStream() throws {
        let streams = try XCTUnwrap(TorrentStream.parse(sample.data(using: .utf8)!))
        XCTAssertEqual(streams.count, 1)
        let s = streams[0]
        XCTAssertEqual(s.quality, "4320p HDR")
        XCTAssertEqual(s.bucket, "4K")
        XCTAssertEqual(s.seeders, 3)
        XCTAssertEqual(s.size, "43.24 GB")
        XCTAssertEqual(s.source, "ThePirateBay")
        XCTAssertEqual(s.releaseName, "Fight Club (1999) 4320p HDR Ai Upscale -Mesc.mkv")
        XCTAssertEqual(s.infoHash, "ad881f4cf5b1468b4eeec3d15a5bc7dc8813e877")
        XCTAssertEqual(s.trackers, ["udp://tracker.opentrackr.org:1337/announce"])
        let magnet = try XCTUnwrap(s.magnetURL?.absoluteString)
        XCTAssertTrue(magnet.hasPrefix("magnet:?xt=urn:btih:ad881f4cf5b1468b4eeec3d15a5bc7dc8813e877"))
        XCTAssertTrue(magnet.contains("dn="))
        XCTAssertTrue(magnet.contains("tr=udp"))
    }

    func testDirectURLHasNoMagnet() throws {
        let json = """
        {"streams":[{"name":"Torrentio\\n1080p","title":"Movie\\n👤 10 💾 2.1 GB","url":"https://cdn.example/a.mkv"}]}
        """
        let streams = try XCTUnwrap(TorrentStream.parse(json.data(using: .utf8)!))
        XCTAssertEqual(streams.count, 1)
        XCTAssertEqual(streams[0].bucket, "1080p")
        XCTAssertEqual(streams[0].httpURL?.absoluteString, "https://cdn.example/a.mkv")
        XCTAssertNil(streams[0].magnetURL)
        XCTAssertEqual(streams[0].seeders, 10)
        XCTAssertEqual(streams[0].size, "2.1 GB")
    }

    func testSkipsEntriesWithNoTargetAndDedupesByHash() throws {
        let json = """
        {"streams":[
          {"name":"Torrentio\\n720p","title":"A\\n👤 1","infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          {"name":"Torrentio\\n720p","title":"A\\n👤 9","infoHash":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"},
          {"name":"Torrentio","title":"nope"}
        ]}
        """
        let streams = try XCTUnwrap(TorrentStream.parse(json.data(using: .utf8)!))
        XCTAssertEqual(streams.count, 1)
        XCTAssertEqual(streams[0].seeders, 9)
        XCTAssertEqual(streams[0].bucket, "720p")
    }

    func testDownloadedStreamsRankFirst() throws {
        let json = """
        {"streams":[
          {"name":"Torrentio\\n1080p","title":"A\\n👤 90","infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          {"name":"Torrentio\\n1080p","title":"B\\n👤 2","infoHash":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"},
          {"name":"Torrentio\\n1080p","title":"C\\n👤 40","infoHash":"cccccccccccccccccccccccccccccccccccccccc"}
        ]}
        """
        let streams = try XCTUnwrap(TorrentStream.parse(json.data(using: .utf8)!))
        let index = #"{"streams":[{"id":"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB","status":"ready","progress":1,"name":"b.mp4"},{"id":"cccccccccccccccccccccccccccccccccccccccc","status":"downloading","progress":0.4,"name":"c.mp4"}]}"#
        let have = StreamHost.readyHashes(from: Data(index.utf8))
        XCTAssertEqual(have, ["bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"])
        XCTAssertEqual(TorrentStream.ranked(streams, downloaded: have).map(\.seeders), [2, 90, 40])
        XCTAssertEqual(TorrentStream.ranked(streams, downloaded: []).map(\.seeders), [90, 40, 2])
        XCTAssertEqual(StreamHost.readyHashes(from: Data("nope".utf8)), [])
    }

    func testCachedHashBuildsPlayURLWithoutPrepare() {
        let hash = "8b4e24d853406ec09ceaeede854777ff0c7abcf3"
        let url = StreamHost.fileURL(infoHash: hash)
        XCTAssertEqual(url.absoluteString, "http://100.83.52.15:8021/files/\(hash)")
        XCTAssertEqual(
            StreamHost.funnelFileURL(infoHash: hash).absoluteString,
            "https://queensborough-4.tail70b2c1.ts.net:8443/stream-files/\(hash)"
        )
        let ready = #"{"id":"\#(hash)","status":"ready","progress":1,"name":"a.mp4","error":"","url":null}"#
        XCTAssertEqual(StreamHost.playURL(from: Data(ready.utf8), infoHash: hash), url)
        let busy = #"{"id":"\#(hash)","status":"downloading","progress":0.5,"name":"a.mp4","error":"","url":null}"#
        XCTAssertNil(StreamHost.playURL(from: Data(busy.utf8), infoHash: hash))
    }

    func testReadyStreamsParsesNamesAndSkipsBusy() {
        let index = """
        {"streams":[
          {"id":"8b4e24d853406ec09ceaeede854777ff0c7abcf3","status":"ready","progress":1,"name":"Crazy.Rich.Asians.2018.1080p.BluRay.H264.AAC-RARBG.mp4"},
          {"id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","status":"downloading","progress":0.4,"name":"other.mkv"}
        ]}
        """
        let ready = StreamHost.readyStreams(from: Data(index.utf8))
        XCTAssertEqual(ready.map(\.id), ["8b4e24d853406ec09ceaeede854777ff0c7abcf3"])
        XCTAssertEqual(ready.first?.name, "Crazy.Rich.Asians.2018.1080p.BluRay.H264.AAC-RARBG.mp4")
        XCTAssertEqual(StreamHost.movie(forReadyHash: ready[0].id)?.title, "Crazy Rich Asians")
    }

    func testLegacyFoundStreamsMigrationKeepsOnlyOnCoach() throws {
        let json = """
        [
          {"id":"a","movieId":"tmdb-1","movieTitle":"Skip Me","releaseName":"a.mkv","bucket":"1080p","quality":"1080p","seeders":1,"onCoach":false,"infoHash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          {"id":"b","movieId":"tmdb-455207","movieTitle":"Crazy Rich Asians","imdbId":"tt3104988","releaseName":"cra.mp4","bucket":"1080p","quality":"1080p","seeders":9,"onCoach":true,"infoHash":"8b4e24d853406ec09ceaeede854777ff0c7abcf3","posterURL":"https://example.com/p.jpg","foundAt":1}
        ]
        """
        let rows = StreamPlaybackBackfill.playbacks(fromLegacyFoundStreams: Data(json.utf8))
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].movieId, "tmdb-455207")
        XCTAssertEqual(rows[0].streams.count, 1)
        XCTAssertEqual(rows[0].streams[0].infoHash, "8b4e24d853406ec09ceaeede854777ff0c7abcf3")
        XCTAssertTrue(rows[0].streams[0].onCoach)
        XCTAssertEqual(rows[0].streams[0].status, .ready)
    }

    func testBucketsAndInvalidJSON() {
        XCTAssertEqual(TorrentStream.bucket(for: "4k DV | HDR"), "4K")
        XCTAssertEqual(TorrentStream.bucket(for: "1080p"), "1080p")
        XCTAssertEqual(TorrentStream.bucket(for: "DVDRip"), "SD")
        XCTAssertNil(TorrentStream.parse(Data("nope".utf8)))
        XCTAssertEqual(TorrentStream.parse(Data(#"{"streams":[]}"#.utf8))?.count, 0)
    }

    private let sample = """
    {"streams":[{
      "name": "Torrentio\\n4320p HDR",
      "title": "Fight Club (1999) 4320p HDR Ai Upscale 5.1 MultiSubs MKV -Mesc\\n👤 3 💾 43.24 GB ⚙️ ThePirateBay\\nMulti Subs",
      "infoHash": "ad881f4cf5b1468b4eeec3d15a5bc7dc8813e877",
      "fileIdx": 0,
      "sources": ["dht:1140fb426be75c3263a21010cfe4f41e88890616", "tracker:udp://tracker.opentrackr.org:1337/announce"],
      "behaviorHints": {"filename": "Fight Club (1999) 4320p HDR Ai Upscale -Mesc.mkv"}
    }]}
    """
}
