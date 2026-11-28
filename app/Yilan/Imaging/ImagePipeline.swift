import Foundation

/// 大图加载：内存缓存 + 合并重复请求 + 取消过期的预加载
actor ImagePipeline {
    static let shared = ImagePipeline()

    /// 解码函数（测试里换成可控的假解码）
    typealias Decode = @Sendable (MediaItem, ImageDecoder.Variant) async throws -> DecodedImage

    struct Key: Hashable, Sendable {
        let item: MediaItem
        let variant: ImageDecoder.Variant

        var url: URL { item.url }
    }

    private final class KeyBox: NSObject {
        let key: Key
        init(_ key: Key) { self.key = key }
        override var hash: Int { key.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? KeyBox)?.key == key }
    }

    // NSCache 支持跨线程读写；选图时可以立即读取已完成的帧，队列仍由 actor 管理。
    private final class ImageCache: @unchecked Sendable {
        let storage = NSCache<KeyBox, DecodedImage>()

        init() {
            storage.totalCostLimit = 900 * 1024 * 1024
            storage.countLimit = 16
        }
    }

    private struct Work {
        let id: UUID
        let task: Task<DecodedImage, Error>
    }

    private struct RawRequest {
        let id: UUID
        let key: Key
        var foreground: Bool
        var permit: CheckedContinuation<Void, Error>?
    }

    private nonisolated let cache = ImageCache()
    private var inFlight: [Key: Work] = [:]
    // 前台在前；每次看图请求把自己的任务移到最前，预加载则保持翻页顺序。
    private var pendingRaw: [RawRequest] = []
    private var activeRaw: UUID?
    // 已取消的预取也要等 ImageIO 返回才释放名额。当前照片仍可直接取预览。
    private var warmingRawPreview: UUID?
    private var preloadGeneration = 0
    /// 已知打不开的文件（只记文件本身损坏的；文件不见了、读不了不记，下次还会重试）
    private var failures: [Key: DecodeFailure] = [:]
    private let decode: Decode

    init(decode: @escaping Decode = { try await ImageDecoder.decode($0, variant: $1) }) {
        self.decode = decode
    }

    static func key(_ item: MediaItem, _ variant: ImageDecoder.Variant) -> Key {
        Key(item: item, variant: variant)
    }

    /// 只查缓存，不触发解码
    nonisolated func cached(_ item: MediaItem, _ variant: ImageDecoder.Variant) -> DecodedImage? {
        cache.storage.object(forKey: KeyBox(Self.key(item, variant)))
    }

    /// 取图：命中缓存直接返回；已经在解码就等它；否则开始解码。
    /// 共用的解码被别人取消了（例如切换太快时过期的 cancelAll），而调用方自己没被取消，就重新解码一次。
    /// 预加载不重试：它被取消正是 cancelAll 想要的
    func image(_ item: MediaItem, _ variant: ImageDecoder.Variant,
               priority: TaskPriority = .userInitiated, retryIfCancelled: Bool = true) async throws -> DecodedImage {
        do {
            return try await load(item, variant, priority: priority)
        } catch is CancellationError where retryIfCancelled && !Task.isCancelled {
            return try await load(item, variant, priority: priority)
        }
    }

    private func load(_ item: MediaItem, _ variant: ImageDecoder.Variant, priority: TaskPriority) async throws -> DecodedImage {
        try Task.checkCancellation()
        let key = Self.key(item, variant)
        if let hit = cache.storage.object(forKey: KeyBox(key)) { return hit }
        if let failure = failures[key] { throw failure }
        return try await request(key, priority: priority).value
    }

    private func request(_ key: Key, priority: TaskPriority) -> Task<DecodedImage, Error> {
        let foreground = priority.rawValue > TaskPriority.utility.rawValue
        if let running = inFlight[key] {
            if foreground { promoteRaw(running.id) }
            return running.task
        }
        return start(key, priority: priority, foreground: foreground)
    }

    private func start(_ key: Key, priority: TaskPriority, foreground: Bool) -> Task<DecodedImage, Error> {
        let id = UUID()
        let queued = key.item.format == .raw && key.variant != .rawPreview
        if queued {
            let request = RawRequest(id: id, key: key, foreground: foreground)
            if foreground {
                pendingRaw.insert(request, at: 0)
            } else {
                pendingRaw.append(request)
            }
        }
        let decode = self.decode
        let task = Task.detached(priority: priority) {
            do {
                if queued {
                    try await self.waitForRawSlot(id)
                    try Task.checkCancellation()
                }
                let result = try await decode(key.item, key.variant)
                if queued { try Task.checkCancellation() }
                await self.finished(key, id: id, result: .success(result))
                return result
            } catch {
                await self.finished(key, id: id, result: .failure(error))
                throw error
            }
        }
        inFlight[key] = Work(id: id, task: task)
        return task
    }

    private func waitForRawSlot(_ id: UUID) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (permit: CheckedContinuation<Void, Error>) in
            guard let index = pendingRaw.firstIndex(where: { $0.id == id }) else {
                permit.resume(throwing: CancellationError())
                return
            }
            pendingRaw[index].permit = permit
            startNextRaw()
        }
    }

    private func promoteRaw(_ id: UUID) {
        guard let index = pendingRaw.firstIndex(where: { $0.id == id }) else { return }
        var request = pendingRaw.remove(at: index)
        request.foreground = true
        pendingRaw.insert(request, at: 0)
        startNextRaw()
    }

    private func startNextRaw() {
        guard activeRaw == nil, let request = pendingRaw.first, let permit = request.permit else { return }
        pendingRaw.removeFirst()
        activeRaw = request.id
        permit.resume()
    }

    private func finished(_ key: Key, id: UUID, result: Result<DecodedImage, Error>) {
        if warmingRawPreview == id { warmingRawPreview = nil }
        if inFlight[key]?.id == id {
            inFlight[key] = nil
            switch result {
            case .success(let image):
                cache.storage.setObject(image, forKey: KeyBox(key), cost: image.memoryCost)
            case .failure(let error):
                if let failure = error as? DecodeFailure, failure.kind.isRemembered {
                    failures[key] = failure
                }
            }
        }
        if activeRaw == id {
            // 即使任务已取消，ImageIO 也可能继续工作；等它实际返回才释放名额。
            activeRaw = nil
            startNextRaw()
        }
    }

    /// 后台预加载（不等待结果）
    func preload(_ item: MediaItem, _ variant: ImageDecoder.Variant) {
        let key = Self.key(item, variant)
        guard cached(item, variant) == nil, failures[key] == nil, inFlight[key] == nil else { return }
        _ = start(key, priority: .utility, foreground: false)
    }

    /// 一次更新取消过期预加载、登记当前图，并让仍在等待的 RAW 按新方向排序。
    func updatePreloads(_ requests: [(MediaItem, ImageDecoder.Variant)], keeping keep: Set<URL>, generation: Int,
                        current: (MediaItem, ImageDecoder.Variant)? = nil, warmNearestRawPreview: Bool = false) {
        guard !Task.isCancelled, generation >= preloadGeneration else { return }
        preloadGeneration = generation
        let currentKey = current.map { Self.key($0.0, $0.1) }
        cancelOutside(currentKey.map { keep.union([$0.url]) } ?? keep)
        if let currentKey, cache.storage.object(forKey: KeyBox(currentKey)) == nil, failures[currentKey] == nil {
            _ = request(currentKey, priority: .userInitiated)
        }
        for (item, variant) in requests { preload(item, variant) }
        for (item, variant) in requests.reversed() {
            let key = Self.key(item, variant)
            guard key != currentKey, let index = pendingRaw.firstIndex(where: { $0.key == key }) else { continue }
            var request = pendingRaw.remove(at: index)
            request.foreground = false
            let beforePreloads = pendingRaw.firstIndex(where: { !$0.foreground }) ?? pendingRaw.endIndex
            pendingRaw.insert(request, at: beforePreloads)
        }
        startNextRaw()
        if warmNearestRawPreview, warmingRawPreview == nil,
           let (item, variant) = requests.first(where: { $0.0.format == .raw }),
           cached(item, variant) == nil {
            preload(item, .rawPreview)
            warmingRawPreview = inFlight[Self.key(item, .rawPreview)]?.id
        }
    }

    /// 取消不在 keep 里的进行中的解码（切换太快时，旧的预加载不再需要）
    func cancelAll(except keep: Set<URL>) {
        cancelOutside(keep)
        startNextRaw()
    }

    private func cancelOutside(_ keep: Set<URL>) {
        for (key, work) in inFlight where !keep.contains(key.url) {
            work.task.cancel()
            inFlight[key] = nil
        }
        let canceled = pendingRaw.filter { !keep.contains($0.key.url) }
        pendingRaw.removeAll { !keep.contains($0.key.url) }
        for request in canceled { request.permit?.resume(throwing: CancellationError()) }
    }

    /// 忘掉记住的失败（重新打开文件夹时调用：文件可能已经被修好或换掉）
    func clearFailures() {
        failures.removeAll()
    }

    /// 这些文件在磁盘上变了（文件夹同步）：忘掉记住的失败，下次重新解码。
    /// 缓存按文件版本区分，旧版本会自然被挤出去
    func forget(_ urls: Set<URL>) {
        failures = failures.filter { !urls.contains($0.key.url) }
    }

    /// 内存紧张：清空大图缓存（正在显示的那张由界面持有，不受影响）
    func trimMemory() {
        cache.storage.removeAllObjects()
    }

    func removeAll() {
        cache.storage.removeAllObjects()
        failures.removeAll()
    }

    // MARK: - 测试用

    func isInFlight(_ item: MediaItem, _ variant: ImageDecoder.Variant) -> Bool {
        inFlight[Self.key(item, variant)] != nil
    }

    func isQueuedForeground(_ item: MediaItem, _ variant: ImageDecoder.Variant) -> Bool {
        let key = Self.key(item, variant)
        return pendingRaw.contains { $0.key == key && $0.foreground }
    }

    func rememberedFailure(_ item: MediaItem, _ variant: ImageDecoder.Variant) -> DecodeFailure? {
        failures[Self.key(item, variant)]
    }
}
