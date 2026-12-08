import Foundation

/// Downloads that feed `StreamCache`. The real one wraps a background `URLSession`; tests inject a fake.
@MainActor
protocol StreamDownloading: AnyObject {
    var onEvent: (@MainActor (StreamDownloadEvent) -> Void)? { get set }
    func start(hash: String, from url: URL, resumeData: Data?, allowsCellular: Bool)
    func cancel(hash: String)
    func cancelAll()
}

enum StreamDownloadEvent: Equatable {
    case progress(hash: String, Double)
    /// The finished download has been moved to `partURL(hash)`; the cache renames it into place.
    case finished(hash: String)
    case interrupted(hash: String, resumeData: Data?, message: String)
}

/// Played streams kept on the phone. Files: Application Support/StreamCache/<hash>.mp4.
/// State is rebuilt from the directory on launch, so it never depends on UserDefaults.
@Observable @MainActor
final class StreamCache {
    enum Entry: Equatable {
        case downloading(progress: Double)
        case cached(bytes: Int64)
        case failed(String)
    }

    /// UserDefaults key for "Keep played streams on this phone".
    nonisolated static let modeKey = "rated:keepPlayedStreams"
    /// UserDefaults key for "Allow downloads on cellular".
    nonisolated static let cellularKey = "rated:streamCacheCellular"

    nonisolated static let defaultDirectory: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("StreamCache", isDirectory: true)

    static let shared = StreamCache(
        directory: defaultDirectory,
        downloader: BackgroundStreamDownloader(partURL: { partURL(hash: $0, in: defaultDirectory) })
    )

    private(set) var entries: [String: Entry] = [:]
    let directory: URL
    private let downloader: StreamDownloading
    private let defaults: UserDefaults

    var totalBytes: Int64 {
        entries.values.reduce(0) { sum, entry in
            if case .cached(let bytes) = entry { sum + bytes } else { sum }
        }
    }

    init(directory: URL, downloader: StreamDownloading, defaults: UserDefaults = .standard) {
        self.directory = directory
        self.downloader = downloader
        self.defaults = defaults
        rebuild()
        downloader.onEvent = { [weak self] in self?.handle($0) }
    }

    // MARK: - Paths (pure, so the play path can use them without the instance)

    nonisolated static func fileURL(hash: String, in directory: URL) -> URL {
        directory.appendingPathComponent(hash.lowercased()).appendingPathExtension("mp4")
    }

    nonisolated static func partURL(hash: String, in directory: URL) -> URL {
        fileURL(hash: hash, in: directory).appendingPathExtension("part")
    }

    nonisolated static func resumeURL(hash: String, in directory: URL) -> URL {
        directory.appendingPathComponent(hash.lowercased()).appendingPathExtension("resume")
    }

    /// The local copy for a hash, or nil when it isn't on disk.
    nonisolated static func cachedFile(infoHash: String, in directory: URL = defaultDirectory) -> URL? {
        let url = fileURL(hash: infoHash, in: directory)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Local file first, otherwise whatever `network` picks.
    nonisolated static func playURL(infoHash: String, in directory: URL = defaultDirectory,
                                    network: () async -> URL) async -> URL {
        if let local = cachedFile(infoHash: infoHash, in: directory) { return local }
        return await network()
    }

    // MARK: - Actions

    /// Called when a stream that is ready on the server starts playing. No-op unless the mode is on.
    func noteStreamPlayed(infoHash: String, source: URL) {
        guard defaults.bool(forKey: Self.modeKey) else { return }
        start(infoHash: infoHash, source: source)
    }

    /// Starts a download unless one is running or the file is already cached.
    func start(infoHash: String, source: URL) {
        let hash = infoHash.lowercased()
        switch entries[hash] {
        case .downloading, .cached: return
        case .failed, nil: break
        }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        entries[hash] = .downloading(progress: 0)
        let resume = try? Data(contentsOf: Self.resumeURL(hash: hash, in: directory))
        downloader.start(hash: hash, from: source, resumeData: resume,
                         allowsCellular: defaults.bool(forKey: Self.cellularKey))
    }

    func remove(infoHash: String) {
        let hash = infoHash.lowercased()
        entries[hash] = nil
        downloader.cancel(hash: hash)
        for url in [Self.fileURL(hash: hash, in: directory), Self.partURL(hash: hash, in: directory),
                    Self.resumeURL(hash: hash, in: directory)] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func removeAll() {
        entries = [:]
        downloader.cancelAll()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for url in files { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: - State

    /// Complete `<hash>.mp4` files become `cached`; partial (`.part`) files are deleted; anything else is ignored.
    private func rebuild() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var rebuilt: [String: Entry] = [:]
        for url in files {
            switch url.pathExtension {
            case "mp4":
                let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
                rebuilt[url.deletingPathExtension().lastPathComponent] = .cached(bytes: Int64(bytes))
            case "part":
                try? FileManager.default.removeItem(at: url)
            default: break
            }
        }
        entries = rebuilt
    }

    private func handle(_ event: StreamDownloadEvent) {
        switch event {
        case .progress(let hash, let value):
            if case .cached = entries[hash] { return }
            entries[hash] = .downloading(progress: value)
        case .finished(let hash):
            finalize(hash)
        case .interrupted(let hash, let resumeData, let message):
            guard case .downloading = entries[hash] else { return }
            let resume = Self.resumeURL(hash: hash, in: directory)
            if let resumeData { try? resumeData.write(to: resume) } else { try? FileManager.default.removeItem(at: resume) }
            entries[hash] = .failed(message)
        }
    }

    /// Renames the finished `.part` into place so a half file is never played.
    private func finalize(_ hash: String) {
        let part = Self.partURL(hash: hash, in: directory)
        var final = Self.fileURL(hash: hash, in: directory)
        do {
            try? FileManager.default.removeItem(at: final)
            try FileManager.default.moveItem(at: part, to: final)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? final.setResourceValues(values)
            let bytes = (try? final.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 } ?? 0
            entries[hash] = .cached(bytes: Int64(bytes))
            try? FileManager.default.removeItem(at: Self.resumeURL(hash: hash, in: directory))
        } catch {
            entries[hash] = .failed(error.localizedDescription)
        }
    }
}

/// Background `URLSession` downloads that keep going while the app is suspended.
final class BackgroundStreamDownloader: NSObject, StreamDownloading, URLSessionDownloadDelegate, @unchecked Sendable {
    @MainActor var onEvent: (@MainActor (StreamDownloadEvent) -> Void)?
    private let partURL: @Sendable (String) -> URL
    private var session: URLSession!

    init(partURL: @escaping @Sendable (String) -> URL) {
        self.partURL = partURL
        super.init()
        let config = URLSessionConfiguration.background(withIdentifier: "com.iamjasonbian.rated.streamcache")
        config.sessionSendsLaunchEvents = true
        config.waitsForConnectivity = true
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        // Downloads that survived a relaunch show up as downloading again.
        session.getAllTasks { [weak self] tasks in
            for task in tasks {
                guard let hash = task.taskDescription, let task = task as? URLSessionDownloadTask else { continue }
                let total = task.countOfBytesExpectedToReceive
                self?.post(.progress(hash: hash, total > 0 ? Double(task.countOfBytesReceived) / Double(total) : 0))
            }
        }
    }

    @MainActor
    func start(hash: String, from url: URL, resumeData: Data?, allowsCellular: Bool) {
        let task: URLSessionDownloadTask
        if let resumeData {
            task = session.downloadTask(withResumeData: resumeData)
        } else {
            var request = URLRequest(url: url)
            request.allowsExpensiveNetworkAccess = allowsCellular
            task = session.downloadTask(with: request)
        }
        task.taskDescription = hash
        task.resume()
    }

    @MainActor
    func cancel(hash: String) {
        session.getAllTasks { tasks in tasks.filter { $0.taskDescription == hash }.forEach { $0.cancel() } }
    }

    @MainActor
    func cancelAll() {
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
    }

    private nonisolated func post(_ event: StreamDownloadEvent) {
        Task { @MainActor [weak self] in self?.onEvent?(event) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let hash = downloadTask.taskDescription, totalBytesExpectedToWrite > 0 else { return }
        post(.progress(hash: hash, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let hash = downloadTask.taskDescription else { return }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            post(.interrupted(hash: hash, resumeData: nil, message: "Server answered \(http.statusCode)"))
            return
        }
        let part = partURL(hash)
        do {
            try FileManager.default.createDirectory(at: part.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: part)
            try FileManager.default.moveItem(at: location, to: part)
            post(.finished(hash: hash))
        } catch {
            post(.interrupted(hash: hash, resumeData: nil, message: error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let hash = task.taskDescription else { return }
        let nsError = error as NSError
        post(.interrupted(hash: hash,
                          resumeData: nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data,
                          message: error.localizedDescription))
    }
}
