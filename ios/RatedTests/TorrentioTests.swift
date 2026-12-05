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
