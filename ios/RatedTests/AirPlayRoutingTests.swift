import XCTest
@testable import Rated

final class AirPlayRoutingTests: XCTestCase {
    private let sampleHash = "0123456789abcdef0123456789abcdef01234567"

    func testTailnetURLSwapsToFunnelWhenExternalActive() {
        let direct = StreamHost.fileURL(infoHash: sampleHash)
        XCTAssertEqual(StreamHost.routedURL(current: direct, externalActive: true), StreamHost.funnelFileURL(infoHash: sampleHash))
    }

    func testTailnetURLKeptWhenNotExternal() {
        let direct = StreamHost.fileURL(infoHash: sampleHash)
        XCTAssertEqual(StreamHost.routedURL(current: direct, externalActive: false), direct)
    }

    func testFunnelURLUnchangedWhenExternalActive() {
        let funnel = StreamHost.funnelFileURL(infoHash: sampleHash)
        XCTAssertEqual(StreamHost.routedURL(current: funnel, externalActive: true), funnel)
    }

    func testUnrelatedURLUnchanged() {
        let other = URL(string: "https://example.com/movie.mp4")!
        XCTAssertEqual(StreamHost.routedURL(current: other, externalActive: true), other)
    }
}
