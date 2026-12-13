import XCTest
@testable import Rated

private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var routes: [String: (Int, String)] = [:]
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url?.path ?? ""
        let (status, body) = Self.routes[path] ?? (404, "{}")
        let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class HomeRailsTests: XCTestCase {
    private let contract = """
    {"seed":"horror","rails":[
      {"id":"for_you","title":"For you","kind":"picks","items":[
        {"movie":{"movie_id":"tmdb-1","title":"Talk to Me","poster_url":"p","year":2023},
         "because":{"kind":"same_director","text":"Because you loved X"}},
        {"movie":{"movie_id":"tmdb-2","title":"No Reason"}}]},
      {"id":"future","title":"Later","kind":"carousel3d","items":[{"anything":1}]},
      {"id":"chain-trapped","title":"Trapped","kind":"chain","items":[]},
      {"id":"highlights","title":"Highlights","kind":"wall","items":[{"movie":{"movie_id":"tmdb-3","title":"Heat"}}]}
    ]}
    """

    func testDecodesContractWithUnknownKindAndMissingBecause() throws {
        let h = try JSONDecoder().decode(APIHome.self, from: Data(contract.utf8))
        XCTAssertEqual(h.seed, "horror")
        XCTAssertEqual(h.rails.map(\.kind), ["picks", "carousel3d", "chain", "wall"])
        XCTAssertEqual(h.rails[0].items[0].because?.text, "Because you loved X")
        XCTAssertNil(h.rails[0].items[1].because)
        XCTAssertEqual(h.rails[2].items.count, 0)
    }

    @MainActor
    private func withStub(_ routes: [String: (Int, String)], _ body: () async -> Void) async {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubProtocol.self]
        let client = APIClient.shared
        let saved = client.session
        StubProtocol.routes = routes
        client.session = URLSession(configuration: cfg)
        Catalog.shared.invalidate()
        await body()
        client.session = saved
        StubProtocol.routes = [:]
    }

    @MainActor
    func testHomeSkipsUnknownKindAndKeepsServerOrder() async {
        await withStub(["/users/u1/home": (200, contract)]) {
            let rails = await Catalog.shared.home("u1")
            XCTAssertEqual(rails?.map(\.id), ["for_you", "chain-trapped", "highlights"])
            XCTAssertEqual(rails?[0].items.map(\.caption), ["Because you loved X", nil])
        }
    }

    @MainActor
    func test404FallsBackToRecommendationsAndPopular() async {
        let recs = """
        [{"movie":{"movie_id":"tmdb-9","title":"Pick"},"predicted":4.5,"because":["ann","bo","cy"],"reason":"similar_taste"},
         {"movie":{"movie_id":"tmdb-8","title":"Pop"},"predicted":4.0,"because":[],"reason":"popular"}]
        """
        let popular = #"{"results":[{"id":3,"title":"Heat"},{"id":4,"title":"Ronin"}]}"#
        await withStub(["/users/u1/recommendations": (200, recs), "/tmdb/popular": (200, popular)]) {
            let rails = await Catalog.shared.home("u1")
            XCTAssertEqual(rails?.map(\.id), ["for_you", "highlights"])
            XCTAssertEqual(rails?[0].kind, .picks)
            XCTAssertEqual(rails?[0].items.map(\.movie.id), ["tmdb-9"])
            XCTAssertEqual(rails?[0].items.first?.caption, "Loved by ann, bo")
            XCTAssertEqual(rails?[1].kind, .wall)
            XCTAssertEqual(rails?[1].items.map(\.movie.id), ["tmdb-3", "tmdb-4"])
        }
    }

    @MainActor
    func testFallbackWithoutSimilarTasteRowsIsHighlightsOnly() async {
        let recs = #"[{"movie":{"movie_id":"tmdb-8"},"predicted":4,"because":[],"reason":"popular"}]"#
        let popular = #"{"results":[{"id":3,"title":"Heat"}]}"#
        await withStub(["/users/u1/recommendations": (200, recs), "/tmdb/popular": (200, popular)]) {
            let rails = await Catalog.shared.home("u1")
            XCTAssertEqual(rails?.map(\.id), ["highlights"])
        }
    }

    @MainActor
    func testUnreachableBackendReturnsNil() async {
        await withStub([:]) {
            let rails = await Catalog.shared.home("u1")
            XCTAssertNil(rails)
        }
    }
}
