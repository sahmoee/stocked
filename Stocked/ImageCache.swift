import SowensKit
// ImageCache.swift
// • Memory + disk two-layer cache (unchanged, already solid)
// • Image prefetch queue — pre-loads next N images in scroll direction (#8)
// • NSCache count + cost limits to prevent memory pressure
// • Parallel fetch using TaskGroup

import SwiftUI
import PhotosUI
import ImageIO
import UIKit

/// Lightweight identity for locally stored image data. Sampling a few bytes avoids
/// hashing or decoding the entire JPEG every time SwiftUI reevaluates a view.
nonisolated struct ImageDataSignature: Hashable, Sendable {
    let byteCount: Int
    let fingerprint: UInt64

    init?(_ data: Data?) {
        guard let data, !data.isEmpty else { return nil }
        byteCount = data.count

        var hash: UInt64 = 14_695_981_039_346_656_037
        data.withUnsafeBytes { rawBuffer in
            let bytes = rawBuffer.bindMemory(to: UInt8.self)
            let sampleCount = min(32, bytes.count)
            guard sampleCount > 0 else { return }
            for sample in 0..<sampleCount {
                let index = sampleCount == 1
                    ? 0
                    : (sample * (bytes.count - 1)) / (sampleCount - 1)
                hash ^= UInt64(bytes[index])
                hash &*= 1_099_511_628_211
            }
        }
        fingerprint = hash
    }
}

private nonisolated struct CachedImageLoadID: Hashable, Sendable {
    let url: String?
    let dataSignature: ImageDataSignature?
    let resolveName: String?
    let resolveCategory: String?
}

private nonisolated struct CachedImageTaskID: Hashable, Sendable {
    let load: CachedImageLoadID
    let mayLoadVisibleImages: Bool
    let isOnline: Bool
    var retry: Int = 0
}

// MARK: - ImageCache
nonisolated enum ArtworkPreparationResult: @unchecked Sendable {
    case ready(UIImage)
    case unavailable
    case cancelled

    /// A still-visible view can retry evicted work once, but a missing asset is permanent.
    func shouldRetry(completedRetries: Int) -> Bool {
        guard case .cancelled = self else { return false }
        return completedRetries == 0
    }
}

final class ImageCache: @unchecked Sendable {
    nonisolated deinit {}
    static let shared = ImageCache()
    private init() {
        createCacheDir()
        memCache.countLimit = 150
        memCache.totalCostLimit = 50 * 1024 * 1024  // 50MB mem cap
        localDataCache.countLimit = 100
        localDataCache.totalCostLimit = 40 * 1024 * 1024

        // #8 — release in-memory images under memory pressure (keeps disk). Prevents the
        // large image caches from contributing to a jetsam termination during heavy scrolling.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evictMemory()
                CookNowCompute.invalidate()
            }
        }

        // Directory enumeration and legacy-cache deletion can be slow after an image-heavy
        // session. Running either from the singleton initializer used to freeze the first
        // recipe screen that touched ImageCache.shared.
        let directory = cacheDir
        let legacyDirectory = legacyCacheDir
        let recompressedDirectory = recompressedCacheDir
        let maxBytes = maxDiskBytes
        Task.detached(priority: .background) {
            if legacyDirectory != directory {
                try? FileManager.default.removeItem(at: legacyDirectory)
            }
            if recompressedDirectory != directory {
                try? FileManager.default.removeItem(at: recompressedDirectory)
            }
            Self.prune(directory: directory, maxBytes: maxBytes)
        }
    }

    private enum ImageRequestPurpose: Sendable {
        case visible
        case prefetch
    }

    private struct InFlightImageRequest {
        let id: UUID
        let task: Task<UIImage?, Never>
        var waiters: [UUID: ImageRequestPurpose]
    }

    private struct ScheduledPrefetch {
        let id: UUID
        let urls: [String]
        let task: Task<Void, Never>
    }

    private struct PrefetchRequest {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let memCache = NSCache<NSString, UIImage>()
    private let localDataCache = NSCache<NSString, UIImage>()
    private let stateLock = NSLock()
    private var prefetchTasks: [String: PrefetchRequest] = [:]
    private var scheduledPrefetchTasks: [String: ScheduledPrefetch] = [:]
    private var inFlightRequests: [String: InFlightImageRequest] = [:]
    private var artworkPreparations: [String: (id: UUID, task: Task<ArtworkPreparationResult, Never>)] = [:]

    private func withStateLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }

    private let maxDiskBytes = 250 * 1_048_576
    private let cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Stocked/ImageCacheOriginalsV2", isDirectory: true)
    }()
    private let recompressedCacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Stocked/ImageCache", isDirectory: true)
    }()
    private let legacyCacheDir: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return docs.appendingPathComponent("StockedDB/ImageCache", isDirectory: true)
    }()

    private func createCacheDir() {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    /// Older builds used String.hashValue for filenames. That value changes each launch, so
    /// those files cannot be addressed reliably and only consume storage.
    private func removeLegacyUnstableCache() {
        guard legacyCacheDir != cacheDir else { return }
        try? FileManager.default.removeItem(at: legacyCacheDir)
    }

    private func key(for url: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in url.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return String(hash, radix: 16) + ".jpg"
    }
    private func localDataKey(for signature: ImageDataSignature, maxDimension: CGFloat) -> NSString {
        "\(signature.byteCount)-\(signature.fingerprint)-\(Int(maxDimension.rounded()))" as NSString
    }

    func localImage(for signature: ImageDataSignature, maxDimension: CGFloat) -> UIImage? {
        localDataCache.object(forKey: localDataKey(for: signature, maxDimension: maxDimension))
    }

    /// Bundled illustration variants share the existing bounded, memory-pressure-aware cache.
    func artwork(named name: String) -> UIImage? {
        localDataCache.object(forKey: "artwork-v1-\(name)" as NSString)
    }

    func prepareArtwork(named name: String) async -> UIImage? {
        if case .ready(let image) = await prepareArtworkResult(named: name) { return image }
        return nil
    }

    func prepareArtworkResult(named name: String) async -> ArtworkPreparationResult {
        guard !Task.isCancelled else { return .cancelled }
        if let hit = artwork(named: name) { return .ready(hit) }
        if let pending = artworkPreparations[name] {
            let result = await pending.task.value
            return Task.isCancelled ? .cancelled : result
        }
        let id = UUID()
        let worker = Task.detached(priority: .utility) { () -> ArtworkPreparationResult in
            guard !Task.isCancelled else { return .cancelled }
            guard let original = UIImage(named: name) else { return .unavailable }
            // Never decode a full atlas or a multi-megapixel PNG in a SwiftUI body.
            guard let image = original.preparingThumbnail(of: CGSize(width: 720, height: 720)) else {
                return Task.isCancelled ? .cancelled : .unavailable
            }
            guard !Task.isCancelled else { return .cancelled }
            return .ready(image)
        }
        artworkPreparations[name] = (id, worker)
        let result = await worker.value
        // Memory-pressure eviction invalidates the request; it does not mean the asset is missing.
        guard artworkPreparations[name]?.id == id else { return .cancelled }
        artworkPreparations[name] = nil
        if case .ready(let image) = result {
            localDataCache.setObject(image, forKey: "artwork-v1-\(name)" as NSString,
                                     cost: Self.memoryCost(of: image))
        }
        return Task.isCancelled ? .cancelled : result
    }

    func storeLocal(_ image: UIImage, for signature: ImageDataSignature, maxDimension: CGFloat) {
        let cost = Self.memoryCost(of: image)
        localDataCache.setObject(
            image,
            forKey: localDataKey(for: signature, maxDimension: maxDimension),
            cost: cost
        )
    }

    // MARK: - Read
    func image(for url: String) -> UIImage? {
        let k = key(for: url) as NSString
        if let mem = memCache.object(forKey: k) { return mem }
        let path = cacheDir.appendingPathComponent(String(k))
        guard let data = try? Data(contentsOf: path),
              let img = Self.downsample(data, maxDimension: 320) ?? UIImage(data: data) else { return nil }
        let cost = Self.memoryCost(of: img)
        memCache.setObject(img, forKey: k, cost: cost)
        return img
    }

    /// #PERF — memory-only lookup (no disk touch). Safe on the main thread.
    func memoryImage(for url: String) -> UIImage? {
        memCache.object(forKey: key(for: url) as NSString)
    }

    /// Cache-only lookup for offline rendering. It never starts URLSession work.
    func cachedImage(
        for url: String,
        priority: TaskPriority = .utility
    ) async -> UIImage? {
        let canonicalURL = URLCanonicalizer.canonicalString(url)
        if let memory = memoryImage(for: canonicalURL) { return memory }
        return await diskImage(for: canonicalURL, priority: priority)
    }

    /// #PERF — the disk half of `image(for:)`, run off the caller's thread. The old path
    /// did a synchronous Data(contentsOf:) inside fetchImage, which is awaited from
    /// SwiftUI's MainActor — so every cache-hit-on-disk read blocked the main thread and
    /// stuttered image-heavy scrolls. This hops the file read to a background task and
    /// only touches the memory cache back on return.
    private func diskImage(for url: String, priority: TaskPriority) async -> UIImage? {
        guard await ImageFetchLimiter.shared.acquire(priority: priority) else { return nil }
        guard !Task.isCancelled else {
            await ImageFetchLimiter.shared.release()
            return nil
        }
        let image = await readDiskImage(for: url, priority: priority)
        await ImageFetchLimiter.shared.release()
        return image
    }

    /// Performs the disk read while the caller owns an image-work limiter slot.
    private func readDiskImage(for url: String, priority: TaskPriority) async -> UIImage? {
        let k = key(for: url)
        let path = cacheDir.appendingPathComponent(k)
        let task = Task.detached(priority: priority) { () -> UIImage? in
            guard !Task.isCancelled else { return nil }
            guard let data = try? Data(contentsOf: path) else { return nil }
            guard !Task.isCancelled else { return nil }
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path.path)
            return Self.downsample(data, maxDimension: 320) ?? UIImage(data: data)
        }
        let img = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled else { return nil }
        if let img {
            let cost = Self.memoryCost(of: img)
            memCache.setObject(img, forKey: k as NSString, cost: cost)
        }
        return img
    }

    // MARK: - Write
    func store(_ image: UIImage, for url: String) {
        let k    = key(for: url) as NSString
        let cost = Self.memoryCost(of: image)
        memCache.setObject(image, forKey: k, cost: cost)
        let path = cacheDir.appendingPathComponent(String(k))
        let directory = cacheDir
        let maxBytes = maxDiskBytes
        Task.detached(priority: .background) {
            image.jpegData(compressionQuality: 0.80).map { try? $0.write(to: path, options: .atomic) }
            if await ImageDiskPruneGate.shared.shouldPrune() {
                Self.prune(directory: directory, maxBytes: maxBytes)
            }
        }
    }

    /// Cache publisher bytes exactly as received. Decoding may be view-sized for memory,
    /// but the durable cache must not turn an original into a lower-quality JPEG.
    private func storeRemoteOriginal(_ data: Data, decoded image: UIImage, for url: String) {
        let k = key(for: url) as NSString
        let cost = Self.memoryCost(of: image)
        memCache.setObject(image, forKey: k, cost: cost)
        let path = cacheDir.appendingPathComponent(String(k))
        let directory = cacheDir
        let maxBytes = maxDiskBytes
        Task.detached(priority: .background) {
            try? data.write(to: path, options: .atomic)
            if await ImageDiskPruneGate.shared.shouldPrune() {
                Self.prune(directory: directory, maxBytes: maxBytes)
            }
        }
    }

    // MARK: - Fetch (cache-first)
    @discardableResult
    func fetchImage(
        url urlString: String,
        priority: TaskPriority = .userInitiated
    ) async -> UIImage? {
        await fetchImage(url: urlString, priority: priority, purpose: .visible)
    }

    private func fetchImage(
        url urlString: String,
        priority: TaskPriority,
        purpose: ImageRequestPurpose
    ) async -> UIImage? {
        let canonicalURL = URLCanonicalizer.canonicalString(urlString)
        if let mem = memoryImage(for: canonicalURL) { return mem }

        // Coalesce the entire disk/network pipeline. A recipe grid often contains the same
        // image in multiple rails; previously each card started its own disk read and download.
        let waiterID = UUID()
        let request: InFlightImageRequest = withStateLock {
            if var existing = inFlightRequests[canonicalURL] {
                existing.waiters[waiterID] = purpose
                inFlightRequests[canonicalURL] = existing
                return existing
            }
            let id = UUID()
            let task = Task(priority: priority) { [weak self] () -> UIImage? in
                guard let self else { return nil }
                return await self.loadImageUncoalesced(
                    urlString: canonicalURL,
                    priority: priority
                )
            }
            let created = InFlightImageRequest(
                id: id,
                task: task,
                waiters: [waiterID: purpose]
            )
            inFlightRequests[canonicalURL] = created
            return created
        }

        return await withTaskCancellationHandler {
            let image = await request.task.value
            releaseWaiter(
                waiterID,
                requestID: request.id,
                canonicalURL: canonicalURL,
                canceled: Task.isCancelled
            )
            return Task.isCancelled ? nil : image
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.releaseWaiter(
                    waiterID,
                    requestID: request.id,
                    canonicalURL: canonicalURL,
                    canceled: true
                )
            }
        }
    }

    /// Removes one consumer from a coalesced request. If every consumer has gone away,
    /// cancel the underlying disk/network/decode task too; canceling only the wrapper
    /// would otherwise let speculative work continue through the user's next gesture.
    private func releaseWaiter(
        _ waiterID: UUID,
        requestID: UUID,
        canonicalURL: String,
        canceled: Bool
    ) {
        let taskToCancel: Task<UIImage?, Never>? = withStateLock {
            guard var current = inFlightRequests[canonicalURL],
                  current.id == requestID,
                  current.waiters.removeValue(forKey: waiterID) != nil else { return nil }
            if current.waiters.isEmpty {
                inFlightRequests.removeValue(forKey: canonicalURL)
                return canceled ? current.task : nil
            }
            inFlightRequests[canonicalURL] = current
            return nil
        }
        taskToCancel?.cancel()
    }

    private func loadImageUncoalesced(
        urlString: String,
        priority: TaskPriority
    ) async -> UIImage? {
        guard await ImageFetchLimiter.shared.acquire(priority: priority) else { return nil }
        guard !Task.isCancelled else {
            await ImageFetchLimiter.shared.release()
            return nil
        }
        let result = await loadImageWithinLimiter(urlString: urlString, priority: priority)
        await ImageFetchLimiter.shared.release()
        return result
    }

    private func loadImageWithinLimiter(
        urlString: String,
        priority: TaskPriority
    ) async -> UIImage? {
        if let disk = await readDiskImage(for: urlString, priority: priority) { return disk }
        guard !Task.isCancelled, let url = URL(string: urlString) else { return nil }

        // User-selected recipe photos are retained losslessly by RecipeMediaStore. They
        // deliberately use a container-independent custom URL, so resolve and decode them
        // locally instead of sending an unsupported scheme through URLSession.
        if url.scheme?.lowercased() == RecipeMediaStore.scheme {
            let readTask = Task.detached(priority: priority) {
                guard !Task.isCancelled else { return nil as Data? }
                return try? RecipeMediaStore.shared.retainedData(for: urlString)
            }
            let data = await withTaskCancellationHandler {
                await readTask.value
            } onCancel: {
                readTask.cancel()
            }
            guard !Task.isCancelled, let data else { return nil }
            let decodeTask = Task.detached(priority: priority) {
                guard !Task.isCancelled else { return nil as UIImage? }
                return Self.downsample(data, maxDimension: 320) ?? UIImage(data: data)
            }
            let image = await withTaskCancellationHandler {
                await decodeTask.value
            } onCancel: {
                decodeTask.cancel()
            }
            guard !Task.isCancelled else { return nil }
            if let image {
                let cost = Self.memoryCost(of: image)
                memCache.setObject(image, forKey: key(for: urlString) as NSString, cost: cost)
            }
            return image
        }

        let result: UIImage?
        do {
            let (data, response) = try await URLSession.shared.sowensData(for: ImageCache.imageRequest(for: url))
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  response.mimeType?.lowercased().hasPrefix("image/") == true,
                  response.expectedContentLength <= 20 * 1_048_576 || response.expectedContentLength < 0,
                  data.count <= 20 * 1_048_576
            else {
                return nil
            }

            // URLSession resumes on this MainActor-isolated cache. Keep image decoding
            // inside the acquired limiter slot, but move the CPU-heavy ImageIO/UIKit work
            // off the main actor and propagate cancellation to it.
            let decodeTask = Task.detached(priority: priority) {
                guard !Task.isCancelled else { return nil as UIImage? }
                return Self.downsample(data, maxDimension: 320) ?? UIImage(data: data)
            }
            let image = await withTaskCancellationHandler {
                await decodeTask.value
            } onCancel: {
                decodeTask.cancel()
            }
            guard !Task.isCancelled, let image else { return nil }
            storeRemoteOriginal(data, decoded: image, for: urlString)
            result = image
        } catch {
            result = nil
        }
        return result
    }

    /// A request that recipe sites will actually answer.
    ///
    /// Most recipe photos live behind a CDN configured to refuse hotlinking: a bare GET with
    /// no `Referer` and a URLSession user agent comes back 403, and the card shows a grey
    /// placeholder for a picture that loads perfectly in a browser. Sending the image's own
    /// origin as the referrer is what a page on that site would send, and a plain browser
    /// user agent stops the simpler filters. Accept is set so servers that content-negotiate
    /// hand back an image rather than an HTML error page.
    nonisolated static func imageRequest(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if let scheme = url.scheme, let host = url.host {
            request.setValue("\(scheme)://\(host)/", forHTTPHeaderField: "Referer")
        }
        request.setValue("image/jpeg,image/png,image/heic,image/webp;q=0.8,image/avif;q=0.7,image/*;q=0.5",
                         forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 "
                + "(KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )
        request.timeoutInterval = 20
        return request
    }

    /// Decode an image directly at a reduced size using ImageIO (much cheaper than decoding
    /// full-res then resizing). Returns nil if the data isn't a decodable image.
    nonisolated static func downsample(_ data: Data, maxDimension: CGFloat) -> UIImage? {
        let srcOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOptions) else { return nil }
        // UIScreen.main is deprecated in iOS 26 and unavailable from this nonisolated context.
        // Thumbnails are decoded off the main actor, so use the max modern Retina scale (3x):
        // slightly over-sampling a thumbnail is harmless, whereas under-sampling would blur it.
        let scale: CGFloat = 3.0
        let maxPixels = Int(maxDimension * scale)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// NSCache costs must use decoded pixels, not UIImage's point size. Point-based
    /// accounting under-counted Retina recipe photos and allowed several gigabytes of
    /// decoded bitmaps to remain alive during iPad recipe browsing.
    nonisolated static func memoryCost(of image: UIImage) -> Int {
        if let cg = image.cgImage { return cg.bytesPerRow * cg.height }
        return Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }
    // MARK: - Prefetch next N images (#8)
    /// Call from scroll view's onAppear with the upcoming URLs.
    func prefetch(
        urls: [String],
        priority: TaskPriority = .background
    ) {
        for rawURL in urls.prefix(10) {
            let url = URLCanonicalizer.canonicalString(rawURL)
            guard memoryImage(for: url) == nil else { continue }

            withStateLock {
                guard prefetchTasks[url] == nil else { return }
                let id = UUID()
                let task = Task(priority: priority) { [weak self] in
                    guard let self else { return }
                    _ = await self.fetchImage(url: url, priority: priority, purpose: .prefetch)
                    self.withStateLock {
                        if self.prefetchTasks[url]?.id == id {
                            self.prefetchTasks.removeValue(forKey: url)
                        }
                    }
                }
                prefetchTasks[url] = PrefetchRequest(id: id, task: task)
            }
        }
    }

    /// Debounces one screen/rail's speculative batch. Calling this again replaces the
    /// prior batch; calling `cancelScheduledPrefetch` at the next non-idle phase prevents
    /// a one-frame idle transition from starting unnecessary work.
    func schedulePrefetch(
        scope: String,
        urls: [String],
        priority: TaskPriority = .utility,
        debounce: TimeInterval = StockedImageWorkPolicy().idleDebounce
    ) {
        cancelScheduledPrefetch(scope: scope)
        guard ConnectivityMonitor.isOnlineFlag, !urls.isEmpty else { return }
        let id = UUID()
        let boundedURLs = Array(urls.prefix(StockedImageWorkPolicy().maximumPrefetchBatchSize))
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            do {
                try await Task.sleep(for: .seconds(max(0, debounce)))
            } catch {
                return
            }
            guard !Task.isCancelled, ConnectivityMonitor.isOnlineFlag else { return }
            self.prefetch(urls: boundedURLs, priority: priority)
        }
        withStateLock {
            scheduledPrefetchTasks[scope] = ScheduledPrefetch(
                id: id,
                urls: boundedURLs,
                task: task
            )
        }
    }

    func cancelScheduledPrefetch(scope: String) {
        let scheduled = withStateLock { scheduledPrefetchTasks.removeValue(forKey: scope) }
        scheduled?.task.cancel()
        scheduled?.urls.forEach(cancelPrefetch(for:))
    }

    func cancelPrefetch(for rawURL: String) {
        let url = URLCanonicalizer.canonicalString(rawURL)
        let task = withStateLock { prefetchTasks.removeValue(forKey: url) }
        task?.task.cancel()
    }

    private func pruneDiskIfNeeded() {
        Self.prune(directory: cacheDir, maxBytes: maxDiskBytes)
    }

    private nonisolated static func prune(directory: URL, maxBytes: Int) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
        )) ?? []
        var records: [(URL, Int, Date)] = files.map { url in
            let values = try? url.resourceValues(forKeys: keys)
            return (url, values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
        }
        var total = records.reduce(0) { $0 + $1.1 }
        guard total > maxBytes else { return }
        let target = Int(Double(maxBytes) * 0.85)
        records.sort { $0.2 < $1.2 }
        for (url, size, _) in records where total > target {
            try? FileManager.default.removeItem(at: url)
            total -= size
        }
    }

    // MARK: - Stats & Clear
    var diskCacheSizeBytes: Int {
        ((try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: [.fileSizeKey])) ?? [])
            .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
    }
    var diskCacheSizeString: String {
        let mb = Double(diskCacheSizeBytes) / 1_048_576
        return mb < 1 ? "\(diskCacheSizeBytes / 1024) KB" : String(format: "%.1f MB", mb)
    }
    /// #8 — memory-pressure eviction: drop in-memory images and cancel speculative
    /// wrappers. Visible waiters remain authoritative; cancellation of their shared
    /// request here would turn an already-visible card back into a placeholder.
    /// The disk cache remains cheap to reload and survives pressure.
    func evictMemory() {
        artworkPreparations.values.forEach { $0.task.cancel() }
        artworkPreparations.removeAll()
        let tasks = withStateLock { () -> [Task<Void, Never>] in
            let t = prefetchTasks.values.map(\.task) + scheduledPrefetchTasks.values.map(\.task)
            prefetchTasks.removeAll()
            scheduledPrefetchTasks.removeAll()
            return t
        }
        tasks.forEach { $0.cancel() }
        memCache.removeAllObjects()
        localDataCache.removeAllObjects()
    }

    func clearAll() {
        artworkPreparations.values.forEach { $0.task.cancel() }
        artworkPreparations.removeAll()
        let tasks = withStateLock { () -> [Task<Void, Never>] in
            let tasks = prefetchTasks.values.map(\.task) + scheduledPrefetchTasks.values.map(\.task)
            prefetchTasks.removeAll()
            scheduledPrefetchTasks.removeAll()
            inFlightRequests.values.forEach { $0.task.cancel() }
            inFlightRequests.removeAll()
            return tasks
        }
        tasks.forEach { $0.cancel() }
        memCache.removeAllObjects()
        localDataCache.removeAllObjects()
        let directory = cacheDir
        Task.detached(priority: .utility) {
            ((try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil)) ?? [])
                .forEach { try? FileManager.default.removeItem(at: $0) }
        }
    }
}

private actor ImageDiskPruneGate {
    static let shared = ImageDiskPruneGate()
    private var writes = 0

    func shouldPrune() -> Bool {
        writes += 1
        if writes >= 25 {
            writes = 0
            return true
        }
        return false
    }
}

// MARK: - #16 Image fetch concurrency limiter
// When a grid appears, dozens of CachedAsyncImage tasks fire at once, saturating the
// network and main-thread decode. This actor caps simultaneous fetches to keep scrolling
// smooth; queued requests run as slots free up.
actor ImageFetchLimiter {
    struct Snapshot: Equatable, Sendable {
        let active: Int
        let queued: Int
        let maximum: Int
    }

    private struct Waiter {
        let id: UUID
        let priority: TaskPriority
        let continuation: CheckedContinuation<Bool, Never>
    }

    static let shared = ImageFetchLimiter(maxConcurrent: 5)
    // Local photos should not queue behind slow publisher downloads.
    static let localDecodes = ImageFetchLimiter(maxConcurrent: 2)
    private let maxConcurrent: Int
    private var active = 0
    private var waiters: [Waiter] = []

    init(maxConcurrent: Int) { self.maxConcurrent = maxConcurrent }

    func acquire(priority: TaskPriority = Task.currentPriority) async -> Bool {
        guard !Task.isCancelled else { return false }
        if active < maxConcurrent {
            active += 1
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let waiter = Waiter(
                    id: waiterID,
                    priority: priority,
                    continuation: continuation
                )
                // Higher-priority visible work may move ahead of speculative work;
                // equal priorities remain FIFO.
                if let index = waiters.firstIndex(where: {
                    $0.priority.rawValue < priority.rawValue
                }) {
                    waiters.insert(waiter, at: index)
                } else {
                    waiters.append(waiter)
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(waiterID) }
        }
    }

    func release() {
        if !waiters.isEmpty {
            // Transfer this slot directly. Do not decrement/re-increment `active`,
            // which would let a fresh acquire overtake the FIFO waiter.
            waiters.removeFirst().continuation.resume(returning: true)
        } else {
            active = max(0, active - 1)
        }
    }

    /// Internal observability for deterministic concurrency regression tests.
    /// This deliberately exposes counts only—never waiter identities or continuations.
    func snapshot() -> Snapshot {
        Snapshot(active: active, queued: waiters.count, maximum: maxConcurrent)
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(returning: false)
    }
}

// MARK: - CachedAsyncImage
/// A deliberately uniform thumbnail for compact recipe lists.
/// Use this where mixing remote photography with placeholders makes sibling rows look broken;
/// full recipe detail and hero surfaces continue to use real photography.
struct UniformRecipeIcon: View {
    var size: CGFloat = 52

    var body: some View {
        RoundedRectangle(cornerRadius: max(10, size * 0.21))
            .fill(Color.stockedGold.opacity(0.12))
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: "fork.knife")
                    .font(.stockedSystem(size: size * 0.36, weight: .semibold))
                    .foregroundStyle(Color.stockedAccentInk)
            }
            .overlay {
                RoundedRectangle(cornerRadius: max(10, size * 0.21))
                    .stroke(Color.stockedGold.opacity(0.18), lineWidth: 1)
            }
    }
}

struct CachedAsyncImage: View {
    @Environment(AppSession.self) private var session
    @Environment(\.stockedMotion) private var motion
    @Environment(\.stockedScrollActivity) private var scrollActivity
    @State private var connectivity = ConnectivityMonitor.shared
    let url:       String?
    let imageData: Data?
    var height:    CGFloat = 180
    var onUpdate:  ((Data) -> Void)? = nil
    // When set, and the URL is empty or fails to load, resolve an image online by this
    // recipe name (TheMealDB → Spoonacular → Foodish) before showing the placeholder.
    var resolveName: String? = nil
    var resolveCategory: String? = nil

    @State private var loadedImage: UIImage?
    @State private var isLoading   = false
    @State private var showPicker  = false
    @State private var appeared    = false   // #10 fade-in once the image is shown
    @State private var loadGeneration = UUID()
    @State private var retry = 0
    @State private var loadedImageID: CachedImageLoadID?

    private var loadID: CachedImageLoadID {
        CachedImageLoadID(
            url: url,
            dataSignature: ImageDataSignature(imageData),
            resolveName: resolveName,
            resolveCategory: resolveCategory
        )
    }

    private var taskID: CachedImageTaskID {
        CachedImageTaskID(
            load: loadID,
            mayLoadVisibleImages: scrollActivity.mayLoadVisibleImages,
            isOnline: connectivity.isOnline,
            retry: retry
        )
    }

    var body: some View {
        ZStack {
            if loadedImageID == loadID, let img = loadedImage {
                Image(uiImage: img).resizable().scaledToFill()
                    .opacity(appeared ? 1 : 0)
                    .onAppear {
                        motion.animate(.selection, intent: .opacity) { appeared = true }
                    }
            } else {
                ZStack {
                    // #10 — soft shimmering placeholder block instead of a flat color, so the
                    // gap before an image loads reads as "loading" rather than broken.
                    LinearGradient(
                        colors: [Color.stockedGold.opacity(0.18),
                                 Color.stockedGold.opacity(0.32),
                                 Color.stockedGold.opacity(0.18)],
                        startPoint: .topLeading, endPoint: .bottomTrailing)
                    if isLoading {
                        ProgressView().tint(Color.stockedGold)
                    } else {
                        VStack(spacing: 6) {
                            Image(systemName: "fork.knife")
                                .scaledFont(28).foregroundStyle(Color.stockedAccentInk)
                            if height >= 100 {
                                Text(scrollActivity.shouldDeferExpensiveWork ? "Photo paused" : "Photo unavailable")
                                    .font(.stockedSans(12))
                                    .foregroundStyle(session.themeSecondaryText)
                                if !scrollActivity.shouldDeferExpensiveWork && connectivity.isOnline {
                                    Button("Retry photo") {
                                        Task {
                                            if let name = resolveName {
                                                await RecipeImageResolver.shared.clearCachedResolution(for: name)
                                            }
                                            retry += 1
                                        }
                                    }
                                        .font(.stockedSans(12, weight: .semibold))
                                        .frame(minHeight: 44)
                                        .buttonStyle(.plain)
                                        .foregroundStyle(session.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            if onUpdate != nil {
                VStack { Spacer(); HStack { Spacer(); PhotoUpdateButton { showPicker = true } } }
            }
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height)
        .clipped()
        .overlay {
            Rectangle()
                .stroke(session.themeContrastAccent.opacity(0.72), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(resolveName.map { "Photo for \($0)" } ?? "Recipe photo")
        .accessibilityValue(loadedImageID == loadID && loadedImage != nil ? "Loaded" : isLoading ? "Loading photo" : "Photo unavailable")
        .stockedSheet(isPresented: $showPicker) { PhotoPickerSheet { onUpdate?($0) } }
        .task(id: taskID) { await loadImage(activity: scrollActivity) }
    }

    private func loadImage(activity: StockedScrollActivity) async {
        let requestedID = loadID
        if loadedImageID == requestedID, loadedImage != nil { return }
        if loadedImageID != requestedID {
            loadedImage = nil
            loadedImageID = nil
            appeared = false
        }

        // Memory hits are always safe during direct manipulation. They avoid disk,
        // network, and decode work, so show them without waiting for scroll settling.
        if let u = url, !u.isEmpty {
            let canonicalURL = URLCanonicalizer.canonicalString(u)
            if let cached = ImageCache.shared.memoryImage(for: canonicalURL) {
                loadedImage = cached
                loadedImageID = requestedID
                return
            }
        }
        if let data = imageData,
                  let signature = ImageDataSignature(data) {
            let targetHeight = max(height, 96)
            if let cached = ImageCache.shared.localImage(
                for: signature,
                maxDimension: targetHeight
            ) {
                loadedImage = cached
                loadedImageID = requestedID
                return
            }
        }

        let hasRemoteSource = (url?.isEmpty == false) || (resolveName?.isEmpty == false)
        let workSource: StockedImageWorkSource = hasRemoteSource ? .remote : .localEncoded
        let directive = StockedImageWorkPolicy().directive(
            for: .init(source: workSource, purpose: .visible),
            activity: activity,
            remoteAccessAllowed: ConnectivityMonitor.isOnlineFlag
        )
        let allowsRemoteAccess: Bool
        switch directive {
        case .displayNow, .loadNow:
            allowsRemoteAccess = ConnectivityMonitor.isOnlineFlag
        case .localOnly:
            allowsRemoteAccess = false
        case .deferUntilDeceleration, .deferUntilIdle:
            isLoading = false
            return
        }

        let generation = UUID()
        loadGeneration = generation
        isLoading = true
        defer { if loadGeneration == generation { isLoading = false } }

        // User-selected/local recipe photos have no remote original. Decode them once
        // off the main actor instead of repeatedly from SwiftUI's render path.
        if let data = imageData, let signature = ImageDataSignature(data) {
            let targetHeight = max(height, 96)
            if let cached = ImageCache.shared.localImage(for: signature, maxDimension: targetHeight) {
                loadedImage = cached
                loadedImageID = requestedID
                return
            }
            guard await ImageFetchLimiter.localDecodes.acquire(priority: .userInitiated) else { return }
            guard !Task.isCancelled else {
                await ImageFetchLimiter.localDecodes.release()
                return
            }
            let decodeTask = Task.detached(priority: .userInitiated) {
                guard !Task.isCancelled else { return nil as UIImage? }
                return ImageCache.downsample(data, maxDimension: targetHeight) ?? UIImage(data: data)
            }
            let decoded = await withTaskCancellationHandler {
                await decodeTask.value
            } onCancel: {
                decodeTask.cancel()
            }
            await ImageFetchLimiter.localDecodes.release()
            guard !Task.isCancelled else { return }
            if let decoded {
                ImageCache.shared.storeLocal(decoded, for: signature, maxDimension: targetHeight)
                guard loadID == requestedID else { return }
                loadedImage = decoded
                loadedImageID = requestedID
                return
            }
        }

        // No usable local photo: fetch the publisher original before resolving by title.
        if let u = url, !u.isEmpty {
            let img: UIImage?
            if allowsRemoteAccess {
                img = await ImageCache.shared.fetchImage(url: u, priority: .userInitiated)
            } else {
                img = await ImageCache.shared.cachedImage(for: u, priority: .utility)
            }
            if let img {
                guard !Task.isCancelled, loadID == requestedID else { return }
                loadedImage = img
                loadedImageID = requestedID
                return
            }
        }

        // No URL, or it failed — resolve online by recipe name if we were given one.
        if allowsRemoteAccess,
           let name = resolveName, !name.isEmpty,
           let resolved = await RecipeImageResolver.shared.imageURL(for: name, category: resolveCategory) {
            let resolvedImage = await ImageCache.shared.fetchImage(
                url: resolved.absoluteString,
                priority: .userInitiated
            )
            guard !Task.isCancelled, loadID == requestedID else { return }
            loadedImage = resolvedImage
            if resolvedImage != nil { loadedImageID = requestedID }
        }
    }
}

// MARK: - Helpers
private struct PhotoUpdateButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "camera.fill").scaledFont(11)
                Text("Change").font(.stockedSans(11, weight: .semibold))
            }
            .foregroundStyle(Color.stockedWhite).padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.stockedCharcoal.opacity(0.75)).clipShape(RoundedRectangle(cornerRadius: StockedRadius.xl))
        }.buttonStyle(.plain).padding(10)
    }
}

struct PhotoPickerSheet: View {
    let onSelect: (Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedItem: PhotosPickerItem?
    var body: some View {
        PhotosPicker("Select Photo", selection: $selectedItem, matching: .images)
            .onChange(of: selectedItem) { _, item in
                Task {
                    if let data = try? await item?.loadTransferable(type: Data.self) {
                        onSelect(data); dismiss()
                    }
                }
            }
    }
}
