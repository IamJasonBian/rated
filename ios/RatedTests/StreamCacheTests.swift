import XCTest
@testable import Rated

@MainActor
private final class FakeDownloader: StreamDownloading {
    var onEvent: (@MainActor (StreamDownloadEvent) -> Void)?
    var started: [(hash: String, url: URL, resume: Data?)] = []
    var cancelled: [String] = []
    var cancelledAll = false
    func start(hash: String, from url: URL, resumeData: Data?, allowsCellular: Bool) { started.append((hash, url, resumeData)) }
    func cancel(hash: String) { cancelled.append(hash) }
    func cancelAll() { cancelledAll = true }
}

@MainActor
final class StreamCacheTests: XCTestCase {
    private var dir: URL!
    private var defaults: UserDefaults!
    private let hashA = String(repeating: "a", count: 40)
    private let hashB = String(repeating: "b", count: 40)
    private let source = URL(string: "http://100.83.52.15:8021/files/x")!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("StreamCacheTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "StreamCacheTests-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func write(_ name: String, bytes: Int) {
        FileManager.default.createFile(atPath: dir.appendingPathComponent(name).path, contents: Data(count: bytes))
    }

    private func makeCache() -> (StreamCache, FakeDownloader) {
        let fake = FakeDownloader()
        return (StreamCache(directory: dir, downloader: fake, defaults: defaults), fake)
    }

    func testRebuildKeepsCompleteFileDropsPartialIgnoresStray() {
        write("\(hashA).mp4", bytes: 1234)
        write("\(hashB).mp4.part", bytes: 99)
        write("notes.txt", bytes: 5)
        let (cache, _) = makeCache()
        XCTAssertEqual(cache.entries, [hashA: .cached(bytes: 1234)])
        XCTAssertEqual(cache.totalBytes, 1234)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(hashB).mp4.part").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("notes.txt").path))
    }

    func testPlayURLPrefersLocalFileOverNetwork() async {
        let network = URL(string: "https://example.com/files/x")!
        write("\(hashA).mp4", bytes: 10)
        let cached = await StreamCache.playURL(infoHash: hashA.uppercased(), in: dir) { network }
        XCTAssertEqual(cached, dir.appendingPathComponent("\(hashA).mp4"))
        let uncached = await StreamCache.playURL(infoHash: hashB, in: dir) { network }
        XCTAssertEqual(uncached, network)
        write("\(hashB).mp4.part", bytes: 10)
        let partial = await StreamCache.playURL(infoHash: hashB, in: dir) { network }
        XCTAssertEqual(partial, network)
    }

    func testStartIsIdempotentWhileDownloadingAndWhenCached() {
        write("\(hashB).mp4", bytes: 10)
        let (cache, fake) = makeCache()
        cache.start(infoHash: hashA, source: source)
        cache.start(infoHash: hashA.uppercased(), source: source)
        cache.start(infoHash: hashB, source: source)
        XCTAssertEqual(fake.started.map(\.hash), [hashA])
        XCTAssertEqual(cache.entries[hashA], .downloading(progress: 0))
    }

    func testNoteStreamPlayedOnlyStartsWhenModeIsOn() {
        let (cache, fake) = makeCache()
        cache.noteStreamPlayed(infoHash: hashA, source: source)
        XCTAssertTrue(fake.started.isEmpty)
        defaults.set(true, forKey: StreamCache.modeKey)
        cache.noteStreamPlayed(infoHash: hashA, source: source)
        XCTAssertEqual(fake.started.count, 1)
    }

    func testFinishedDownloadRenamesPartIntoPlace() {
        let (cache, fake) = makeCache()
        cache.start(infoHash: hashA, source: source)
        fake.onEvent?(.progress(hash: hashA, 0.5))
        XCTAssertEqual(cache.entries[hashA], .downloading(progress: 0.5))
        write("\(hashA).mp4.part", bytes: 77)
        fake.onEvent?(.finished(hash: hashA))
        XCTAssertEqual(cache.entries[hashA], .cached(bytes: 77))
        XCTAssertNotNil(StreamCache.cachedFile(infoHash: hashA, in: dir))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(hashA).mp4.part").path))
    }

    func testInterruptedKeepsResumeDataAndRestartUsesIt() {
        let (cache, fake) = makeCache()
        cache.start(infoHash: hashA, source: source)
        fake.onEvent?(.interrupted(hash: hashA, resumeData: Data([1, 2, 3]), message: "offline"))
        XCTAssertEqual(cache.entries[hashA], .failed("offline"))
        cache.start(infoHash: hashA, source: source)
        XCTAssertEqual(fake.started.count, 2)
        XCTAssertEqual(fake.started[1].resume, Data([1, 2, 3]))
    }

    func testRemoveAndRemoveAllDeleteFilesAndState() {
        write("\(hashA).mp4", bytes: 10)
        write("\(hashB).mp4", bytes: 20)
        let (cache, fake) = makeCache()
        cache.remove(infoHash: hashA)
        XCTAssertEqual(cache.entries, [hashB: .cached(bytes: 20)])
        XCTAssertNil(StreamCache.cachedFile(infoHash: hashA, in: dir))
        XCTAssertEqual(fake.cancelled, [hashA])
        cache.removeAll()
        XCTAssertTrue(cache.entries.isEmpty)
        XCTAssertTrue(fake.cancelledAll)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
    }
}
