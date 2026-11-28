import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Yilan

// MARK: - 工具

private func freshDefaults() -> UserDefaults {
    let name = "yilan-load-test-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

private func pixel(_ width: Int = 1, _ height: Int = 1) -> CGImage {
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return ctx.makeImage()!
}

private func fakeItem(_ name: String, folder: String = "/tmp/yilan-fake") -> MediaItem {
    let url = URL(fileURLWithPath: "\(folder)/\(name)")
    return MediaItem(url: url, format: SupportedFormats.format(forExtension: url.pathExtension)!,
                     fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1_000))
}

/// 等到条件成立（最多 timeout）
@discardableResult
private func waitUntil(timeout: Duration = .seconds(5), isolation: isolated (any Actor)? = #isolation,
                       _ condition: () async -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

/// 可控的假解码：按 URL 挡住、统计调用和取消次数
private actor FakeDecoder {
    private(set) var calls: [URL: Int] = [:]
    private(set) var cancellations = 0
    /// 这些 URL 的解码会一直等，直到 release
    private var blocked: Set<URL> = []
    var failure: DecodeFailure?
    var delay: Duration = .zero

    func block(_ url: URL) { blocked.insert(url) }
    func release(_ url: URL) { blocked.remove(url) }
    func setFailure(_ f: DecodeFailure?) { failure = f }
    func setDelay(_ d: Duration) { delay = d }
    func callCount(_ url: URL) -> Int { calls[url, default: 0] }

    func decode(_ item: MediaItem, _ variant: ImageDecoder.Variant) async throws -> DecodedImage {
        calls[item.url, default: 0] += 1
        do {
            if delay > .zero { try await Task.sleep(for: delay) }
            while blocked.contains(item.url) { try await Task.sleep(for: .milliseconds(2)) }
        } catch {
            cancellations += 1
            throw error
        }
        if let failure { throw failure }
        return DecodedImage(image: pixel(), pixelSize: CGSize(width: 1, height: 1))
    }
}

private func pipeline(_ fake: FakeDecoder) -> ImagePipeline {
    ImagePipeline { item, variant in try await fake.decode(item, variant) }
}

// MARK: - 管线

@Suite("大图管线：合并请求、取消")
struct PipelineTests {
    let a = fakeItem("a.jpg")
    let variant = ImageDecoder.Variant.display(maxPixel: 1000)

    @Test("同一张图同时请求两次，只解码一次")
    func dedupe() async throws {
        let fake = FakeDecoder()
        let p = pipeline(fake)
        await fake.block(a.url)
        async let first = p.image(a, variant)
        async let second = p.image(a, variant)
        await waitUntil { await fake.callCount(a.url) == 1 }
        try await Task.sleep(for: .milliseconds(20))
        await fake.release(a.url)
        let (x, y) = try await (first, second)
        #expect(x === y)
        #expect(await fake.callCount(a.url) == 1)
        // 之后命中缓存
        _ = try await p.image(a, variant)
        #expect(await fake.callCount(a.url) == 1)
    }

    @Test("cancelAll 取消预加载，预加载不会自己重试")
    func cancelPreload() async {
        let fake = FakeDecoder()
        let p = pipeline(fake)
        await fake.block(a.url)
        await p.preload(a, variant)
        #expect(await waitUntil { await fake.callCount(a.url) == 1 })
        await p.cancelAll(except: [])
        #expect(await waitUntil { await fake.cancellations == 1 })
        try? await Task.sleep(for: .milliseconds(30))
        #expect(await fake.callCount(a.url) == 1)
        #expect(await !p.isInFlight(a, variant))
    }

    @Test("cancelAll 只保留 keep 里的")
    func cancelKeeps() async throws {
        let fake = FakeDecoder()
        let p = pipeline(fake)
        let b = fakeItem("b.jpg")
        await fake.block(a.url)
        await fake.block(b.url)
        await p.preload(a, variant)
        await p.preload(b, variant)
        #expect(await waitUntil {
            let (x, y) = (await fake.callCount(a.url), await fake.callCount(b.url))
            return x == 1 && y == 1
        })
        await p.cancelAll(except: [b.url])
        #expect(await !p.isInFlight(a, variant))
        #expect(await p.isInFlight(b, variant))
        await fake.release(b.url)
        #expect(await waitUntil { p.cached(b, variant) != nil })
    }

    @Test("正在等的解码被别人取消：调用方没被取消就重新解码")
    func foregroundRetries() async throws {
        let fake = FakeDecoder()
        let p = pipeline(fake)
        await fake.block(a.url)
        let waiter = Task { try await p.image(a, variant) }
        #expect(await waitUntil { await fake.callCount(a.url) == 1 })
        await p.cancelAll(except: [])
        #expect(await waitUntil { await fake.callCount(a.url) == 2 })
        await fake.release(a.url)
        _ = try await waiter.value
        #expect(p.cached(a, variant) != nil)
    }

    @Test("旧解码结束时，新解码仍在进行中记录里")
    func inFlightRaceKeepsNewEntry() async throws {
        // 第一次解码被取消后仍然跑完（系统解码函数中途停不下来），两次各挡一道门
        let gates = GatedDecoder()
        let p = ImagePipeline { item, _ in try await gates.decode(item) }
        let old = Task { try await p.image(a, variant) }
        #expect(await waitUntil { await gates.calls == 1 })
        await p.cancelAll(except: [])
        let new = Task { try await p.image(a, variant) }
        #expect(await waitUntil { await gates.calls == 2 })
        await gates.open(1)
        _ = try await old.value
        // 第一次的等待方结束了，第二次的记录必须还在：再来一个请求应当合并到它，而不是第三次解码
        #expect(await p.isInFlight(a, variant))
        await gates.open(2)
        _ = try await new.value
        #expect(await gates.calls == 2)
    }

    @Test("文件不见了不记住失败；损坏的记住；clearFailures 后重试")
    func failuresRemembered() async {
        let fake = FakeDecoder()
        let p = pipeline(fake)
        await fake.setFailure(DecodeFailure(reason: "x", detail: "", kind: .missing))
        _ = try? await p.image(a, variant)
        #expect(await p.rememberedFailure(a, variant) == nil)
        _ = try? await p.image(a, variant)
        #expect(await fake.callCount(a.url) == 2)

        await fake.setFailure(DecodeFailure(reason: "y", detail: "", kind: .corrupt))
        _ = try? await p.image(a, variant)
        #expect(await p.rememberedFailure(a, variant)?.kind == .corrupt)
        _ = try? await p.image(a, variant)
        #expect(await fake.callCount(a.url) == 3)

        await p.clearFailures()
        await fake.setFailure(nil)
        #expect((try? await p.image(a, variant)) != nil)
        #expect(await fake.callCount(a.url) == 4)
    }
}

@Suite("RAW 高清解码队列")
struct RawDecodeQueueTests {
    let display = ImageDecoder.Variant.display(maxPixel: 3000)

    @Test("同一时刻只解一张 RAW 大图，当前图提到队首，内嵌预览不用等")
    func prioritizesCurrentAndDeduplicates() async throws {
        let active = fakeItem("active.nef")
        let neighbor = fakeItem("neighbor.nef")
        let current = fakeItem("current.nef")
        let decoder = GatedDecoder()
        defer { Task { await decoder.releaseAll() } }
        let pipeline = ImagePipeline { item, variant in
            if variant == .rawPreview {
                return DecodedImage(image: pixel(), pixelSize: CGSize(width: 1, height: 1), isPreview: true)
            }
            return try await decoder.decode(item)
        }
        await pipeline.preload(active, .full)
        try #require(await waitUntil { await decoder.calls == 1 })
        await pipeline.preload(neighbor, display)
        await pipeline.preload(current, display)
        await pipeline.preload(current, .rawPreview)
        try #require(await waitUntil { pipeline.cached(current, .rawPreview) != nil })

        let load = Task { try await pipeline.image(current, display) }
        try #require(await waitUntil { await pipeline.isQueuedForeground(current, display) })
        #expect(await decoder.order == [active.url])

        await decoder.open(1)
        try #require(await waitUntil { await decoder.calls == 2 })
        #expect(await decoder.order == [active.url, current.url])

        await decoder.open(2)
        let shown = try await load.value
        #expect(pipeline.cached(current, display) === shown)
        try #require(await waitUntil { await decoder.calls == 3 })
        #expect(await decoder.order == [active.url, current.url, neighbor.url])
        await decoder.open(3)
        try #require(await waitUntil { pipeline.cached(neighbor, display) != nil })
    }

    @Test("只预取最近 RAW 的内嵌预览，取消后等实际退出才开始下一次预取")
    func boundsSpeculativeRawPreviews() async throws {
        let first = fakeItem("first.nef")
        let second = fakeItem("second.nef")
        let previews = GatedDecoder()
        let full = GatedDecoder()
        defer { Task {
            await previews.releaseAll()
            await full.releaseAll()
        } }
        let pipeline = ImagePipeline { item, variant in
            try await (variant == .rawPreview ? previews : full).decode(item)
        }

        await pipeline.updatePreloads([(first, display), (second, display)], keeping: [first.url, second.url],
                                      generation: 1, warmNearestRawPreview: true)
        try #require(await waitUntil { await previews.calls == 1 })
        #expect(await previews.order == [first.url])
        #expect(await !pipeline.isInFlight(second, .rawPreview))

        await pipeline.updatePreloads([(second, display)], keeping: [second.url], generation: 2,
                                      warmNearestRawPreview: true)
        #expect(await !pipeline.isInFlight(first, .rawPreview))
        #expect(await !pipeline.isInFlight(second, .rawPreview))
        await previews.open(1)

        try #require(await waitUntil {
            await pipeline.updatePreloads([(second, display)], keeping: [second.url], generation: 2,
                                          warmNearestRawPreview: true)
            return await previews.calls == 2
        })
        #expect(await previews.order == [first.url, second.url])
        #expect(pipeline.cached(first, .rawPreview) == nil)
        await previews.open(2)
        try #require(await waitUntil { pipeline.cached(second, .rawPreview) != nil })
    }

    @Test("切图时同时登记当前图、调整预加载顺序、取消过期解码")
    func reordersAndDropsObsoleteWork() async throws {
        let old = fakeItem("old.nef")
        let current = fakeItem("current.nef")
        let first = fakeItem("first.nef")
        let second = fakeItem("second.nef")
        let obsolete = fakeItem("obsolete.nef")
        let decoder = GatedDecoder()
        defer { Task { await decoder.releaseAll() } }
        let pipeline = ImagePipeline { item, _ in try await decoder.decode(item) }

        await pipeline.preload(old, display)
        try #require(await waitUntil { await decoder.calls == 1 })
        await pipeline.preload(second, display)
        await pipeline.preload(first, display)
        await pipeline.preload(obsolete, display)
        await pipeline.preload(current, display)
        await pipeline.updatePreloads([(first, display), (second, display)],
                                      keeping: [first.url, second.url], generation: 2, current: (current, display))
        await pipeline.updatePreloads([(obsolete, display)], keeping: [obsolete.url], generation: 1)
        #expect(await decoder.order == [old.url])
        #expect(await !pipeline.isInFlight(old, display))
        #expect(await !pipeline.isInFlight(obsolete, display))
        #expect(await pipeline.isQueuedForeground(current, display))
        let load = Task { try await pipeline.image(current, display) }

        await decoder.open(1)
        try #require(await waitUntil { await decoder.calls == 2 })
        #expect(await decoder.order == [old.url, current.url])
        #expect(pipeline.cached(old, display) == nil)
        await decoder.open(2)
        let shown = try await load.value
        #expect(pipeline.cached(current, display) === shown)
        try #require(await waitUntil { await decoder.calls == 3 })
        #expect(await decoder.order == [old.url, current.url, first.url])
        await decoder.open(3)
        try #require(await waitUntil { await decoder.calls == 4 })
        #expect(await decoder.order == [old.url, current.url, first.url, second.url])
        await decoder.open(4)
        try #require(await waitUntil { pipeline.cached(second, display) != nil })

        await pipeline.updatePreloads([], keeping: [], generation: 3, current: (current, display))
        #expect(await !pipeline.isInFlight(current, display))
    }
}

/// 每次调用各有一道门，按调用次序放行；不理会取消
private actor GatedDecoder {
    private(set) var order: [URL] = []
    var calls: Int { order.count }
    private var opened: Set<Int> = []
    private var waiters: [Int: CheckedContinuation<Void, Never>] = [:]
    private var allOpen = false

    func open(_ n: Int) {
        if let waiter = waiters.removeValue(forKey: n) {
            waiter.resume()
        } else {
            opened.insert(n)
        }
    }

    func releaseAll() {
        allOpen = true
        for waiter in waiters.values { waiter.resume() }
        waiters.removeAll()
    }

    func decode(_ item: MediaItem) async throws -> DecodedImage {
        order.append(item.url)
        let n = calls
        if !allOpen && !opened.contains(n) {
            await withCheckedContinuation { waiters[n] = $0 }
        }
        return DecodedImage(image: pixel(), pixelSize: CGSize(width: 1, height: 1))
    }
}

// MARK: - 解码（样例文件）

/// 把 app/Fixtures/sample 复制到临时目录（测试会删改文件，不动仓库里的）
private func fixtureCopy() throws -> URL {
    let source = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/sample")
    let dest = URL(fileURLWithPath: "/tmp/yilan-fixtures-\(UUID().uuidString)")
    try FileManager.default.copyItem(at: source, to: dest)
    return dest
}

private func realItem(_ url: URL) throws -> MediaItem {
    let v = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
    return MediaItem(url: url, format: try #require(SupportedFormats.format(forExtension: url.pathExtension)),
                     fileSize: Int64(v.fileSize ?? 0), modificationDate: v.contentModificationDate ?? .distantPast)
}

private func rawWithEmbeddedJPEG(in directory: URL) throws -> URL {
    // 前缀故意不给 ImageIO 一个能识别的 RAW 容器，保留真实 JPEG 供后备路径解码。
    var data = Data("test camera container\n".utf8)
    data.append(try Data(contentsOf: directory.appendingPathComponent("IMG_2034.jpg")))
    let url = directory.appendingPathComponent("camera.nef")
    try data.write(to: url)
    return url
}

private func decodeFailure(_ item: MediaItem, _ variant: ImageDecoder.Variant = .display(maxPixel: 2000)) async -> DecodeFailure? {
    do {
        _ = try await ImageDecoder.decode(item, variant: variant)
        return nil
    } catch {
        return error as? DecodeFailure
    }
}

@Suite("解码：样例文件")
struct DecoderFixtureTests {
    @Test("系统解不了的 RAW 仍可显示内嵌 JPEG，尺寸以实际预览为准")
    func rawCameraPreview() async throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try rawWithEmbeddedJPEG(in: dir)
        let item = try realItem(url)
        let bytes = try Data(contentsOf: url)
        #expect(throws: DecodeFailure.self) { try ImageDecoder.decodeStill(item, maxPixel: 2000) }
        await #expect(throws: DecodeFailure.self) { try await ImageDecoder.decode(item, variant: .rawPreview) }
        // 最终相机预览仍按显示尺寸解码，可以超过临时预览的 1600 像素。
        let image = try await ImageDecoder.decode(item, variant: .display(maxPixel: 2000))
        #expect(image.isCameraPreview && !image.isPreview)
        #expect(image.image.width == 2000 && image.image.height == 1500)
        #expect(image.pixelSize == CGSize(width: 2000, height: 1500))
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test("RAW 解码失败、文件为空、文件无法读取和文件移除各有提示")
    func rawFailureClassification() async throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let emptyURL = dir.appendingPathComponent("empty.nef")
        try Data().write(to: emptyURL)
        let empty = try realItem(emptyURL)
        #expect(await decodeFailure(empty)?.reason == String(localized: "文件是空的。"))
        let url = dir.appendingPathComponent("camera.nef")
        try Data("test camera container without preview".utf8).write(to: url)
        let item = try realItem(url)
        let failure = try #require(await decodeFailure(item))
        #expect(failure.kind == .rawDecodeFailed)
        #expect(failure.reason == String(localized: "此版本的 macOS 无法解码这张 RAW 照片，也未能显示相机内嵌的预览图。"))
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        #expect(await decodeFailure(item)?.kind == .unreadable)
        try FileManager.default.removeItem(at: url)
        #expect(await decodeFailure(item)?.kind == .missing)
    }

    @Test("损坏的 JPEG：报“已损坏”")
    func broken() async throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failure = try #require(await decodeFailure(try realItem(dir.appendingPathComponent("broken.jpg"))))
        #expect(failure.kind == .corrupt)
        #expect(failure.reason == String(localized: "文件已损坏，或者不是有效的 \("JPEG") 图片。"))
    }

    @Test("文件被删掉：报“已被移走或删除”，不是“已损坏”")
    func missing() async throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("aurora.jpg")
        let item = try realItem(url)
        try FileManager.default.removeItem(at: url)
        let failure = try #require(await decodeFailure(item))
        #expect(failure.kind == .missing)
        #expect(failure.reason == String(localized: "文件已被移走或删除。"))
        // 视频也一样
        let video = dir.appendingPathComponent("trail.mp4")
        let videoItem = try realItem(video)
        try FileManager.default.removeItem(at: video)
        #expect(await decodeFailure(videoItem)?.kind == .missing)
    }

    @Test("文件被删掉又放回来：管线没有记住失败，可以重新打开")
    func missingThenRestored() async throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("aurora.jpg")
        let backup = dir.appendingPathComponent("aurora.bak")
        let item = try realItem(url)
        try FileManager.default.moveItem(at: url, to: backup)
        let p = ImagePipeline()
        let variant = ImageDecoder.Variant.display(maxPixel: 800)
        await #expect(throws: DecodeFailure.self) { try await p.image(item, variant) }
        try FileManager.default.moveItem(at: backup, to: url)
        let image = try await p.image(item, variant)
        #expect(max(image.image.width, image.image.height) <= 800)
    }

    @Test("GIF：所有帧的内存不超过预算，整段时长不变")
    func gifBudget() throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try realItem(dir.appendingPathComponent("gears.gif"))
        let full = try ImageDecoder.decodeAnimated(item, maxPixel: nil)
        #expect(full.isAnimated)
        #expect(full.memoryCost <= ImageDecoder.animationMemoryBudget)
        // 预算只够几帧：缩小尺寸、隔帧取
        let budget = full.memoryCost / 8
        let small = try ImageDecoder.decodeAnimated(item, maxPixel: nil, memoryBudget: budget)
        #expect(small.memoryCost <= budget)
        #expect(small.frames.count <= full.frames.count)
        let total = { (d: DecodedImage) in d.frameDurations.reduce(0, +) }
        if small.isAnimated { #expect(abs(total(small) - total(full)) < 0.001) }
    }

    @Test("动图计划：超大动图按预算缩小、隔帧")
    func animationPlan() {
        let budget = ImageDecoder.animationMemoryBudget
        // 4000 × 3000、1000 帧：每帧 48 MB，远超预算
        let plan = ImageDecoder.animationPlan(frameCount: 1000, pixelSize: CGSize(width: 4000, height: 3000), target: 4000, budget: budget)
        #expect(plan.maxPixel >= ImageDecoder.minAnimationPixel)
        let scale = Double(plan.maxPixel) / 4000
        let frameBytes = Int(4000 * scale * 4) * Int(3000 * scale)
        let frames = (1000 + plan.step - 1) / plan.step
        #expect(frameBytes * frames <= budget)
        // 小动图不受影响
        let tiny = ImageDecoder.animationPlan(frameCount: 30, pixelSize: CGSize(width: 400, height: 300), target: 400, budget: budget)
        #expect(tiny == .init(maxPixel: 400, step: 1))
        // 帧数超过 600：隔帧取，不截掉后半段
        let long = ImageDecoder.animationPlan(frameCount: 1500, pixelSize: CGSize(width: 100, height: 100), target: 100, budget: budget)
        #expect(long.step == 3)
    }

    @Test("SVG：按要求的尺寸栅格化")
    func svg() async throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try realItem(dir.appendingPathComponent("mountains.svg"))
        let image = try await ImageDecoder.decode(item, variant: .display(maxPixel: 512))
        #expect(max(image.image.width, image.image.height) == 512)
    }

    @Test("超大图：原始分辨率也只解到 16384 像素")
    func hugeImageCap() async throws {
        let dir = URL(fileURLWithPath: "/tmp/yilan-huge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("wide.png")
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, pixel(20_000, 40), nil)
        #expect(CGImageDestinationFinalize(dest))
        let image = try await ImageDecoder.decode(try realItem(url), variant: .full)
        #expect(max(image.image.width, image.image.height) == ImageDecoder.maxDecodePixel)
        #expect(image.isDownsampled)
        #expect(image.pixelSize.width == 20_000)
    }
}

// MARK: - 快速切换

@Suite("快速切换")
@MainActor
struct FastSwitchTests {
    let folder = "/tmp/yilan-fake-\(UUID().uuidString)"

    private func makeModel(_ fake: FakeDecoder) -> (BrowserModel, [MediaItem], ImagePipeline) {
        let items = (0..<8).map { fakeItem(String(format: "%02d.jpg", $0), folder: folder) }
        let p = pipeline(fake)
        let model = BrowserModel(settings: AppSettings(defaults: freshDefaults()),
                                 recents: RecentFolders(defaults: freshDefaults()),
                                 pipeline: p)
        model.screenMaxPixel = 2000
        model.apply(FolderScanner.Result(folder: URL(fileURLWithPath: folder), items: items, initialIndex: 0))
        return (model, items, p)
    }

    private func isFullyShown(_ model: BrowserModel, _ item: MediaItem) -> Bool {
        model.current == item && model.displayedItem == item && model.displayed != nil
            && model.placeholder == nil && model.failure == nil
    }

    @Test("RAW 按画布尺寸解码，窗口变大时补解，放大可看原始分辨率")
    func rawDisplayFitsViewport() async throws {
        let item = fakeItem("photo.raf", folder: folder)
        let originalWidth = 4608
        let originalHeight = 64
        let originalSize = CGSize(width: originalWidth, height: originalHeight)
        let pipeline = ImagePipeline { _, variant in
            let width: Int
            switch variant {
            case .display(let maxPixel): width = min(maxPixel, originalWidth)
            case .rawPreview: width = 160
            case .full: width = originalWidth
            }
            let height = max(1, width * originalHeight / originalWidth)
            return DecodedImage(image: pixel(width, height), pixelSize: originalSize,
                                isPreview: variant == .rawPreview, isDownsampled: width < originalWidth)
        }
        let model = BrowserModel(settings: AppSettings(defaults: freshDefaults()),
                                 recents: RecentFolders(defaults: freshDefaults()), pipeline: pipeline)
        model.displayDidChange(maxPixel: 5120, viewportMaxPixel: 1280)
        model.apply(FolderScanner.Result(folder: URL(fileURLWithPath: folder), items: [item], initialIndex: 0))
        try #require(await waitUntil { isFullyShown(model, item) && model.displayed?.image.width == 1280 })
        #expect(model.displayed?.pixelSize == originalSize)
        #expect(model.displayed?.isDownsampled == true)
        #expect(pipeline.cached(item, .display(maxPixel: 5120)) == nil)

        model.displayDidChange(maxPixel: 5120, viewportMaxPixel: 2050)
        try #require(await waitUntil { model.displayed?.image.width == 2304 })
        let enlarged = try #require(model.displayed)
        #expect(enlarged.image.height == 32)
        #expect(enlarged.pixelSize == originalSize)
        model.select(nil)
        model.select(0)
        #expect(model.displayed === enlarged)

        model.displayDidChange(maxPixel: 5120, viewportMaxPixel: 1000)
        #expect(model.displayed === enlarged)
        #expect(pipeline.cached(item, .display(maxPixel: 1024)) == nil)
        model.requestFullResolution()
        try #require(await waitUntil { model.displayed?.image.width == originalWidth })
        #expect(model.displayed?.image.height == originalHeight)
        #expect(model.displayed?.isDownsampled == false)
    }

    @Test("相机预览走正常显示缓存，切到 JPEG 时清除预览状态")
    func cameraPreviewTracksCurrentImage() async throws {
        let dir = try fixtureCopy()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = try rawWithEmbeddedJPEG(in: dir)
        let pipeline = ImagePipeline()
        let model = BrowserModel(settings: AppSettings(defaults: freshDefaults()),
                                 recents: RecentFolders(defaults: freshDefaults()), pipeline: pipeline)
        model.screenMaxPixel = 640
        model.apply(try FolderScanner.open(url))
        let raw = try #require(model.current)
        try #require(await waitUntil { model.isShowingCameraPreview && !model.isDecodingRaw })
        #expect(isFullyShown(model, raw))
        #expect(pipeline.cached(raw, .display(maxPixel: 640))?.isCameraPreview == true)
        model.displayDidChange(maxPixel: 1280, viewportMaxPixel: 1024)
        try #require(await waitUntil { model.displayed?.image.width == 1024 })
        #expect(model.isShowingCameraPreview)
        let next = try #require(model.items.firstIndex(where: { $0.name == "IMG_2034.jpg" }))
        model.select(next)
        try #require(await waitUntil { isFullyShown(model, model.items[next]) })
        #expect(!model.isShowingCameraPreview)
    }

    @Test("快速切走后，旧缓存查询不能覆盖当前画面")
    func staleCacheLookupDoesNotShowAnotherPhoto() async throws {
        let fake = FakeDecoder()
        let (model, items, _) = makeModel(fake)
        try #require(await waitUntil { isFullyShown(model, items[0]) })
        for item in items.dropFirst() { await fake.block(item.url) }
        var wrong = false
        let observer = Task { @MainActor in
            while !Task.isCancelled {
                if let shown = model.displayedItem, let current = model.current, shown != current { wrong = true }
                await Task.yield()
            }
        }
        for round in 0..<60 {
            model.select(4 + round % 3)
            model.select(0)
            for _ in 0..<20 { await Task.yield() }
        }
        try #require(await waitUntil { isFullyShown(model, items[0]) })
        observer.cancel()
        for item in items.dropFirst() { await fake.release(item.url) }
        #expect(!wrong)
    }

    @Test("同名、同大小、同时间的替换文件会刷新主图和缩略图")
    func sameMetadataReplacementRefreshes() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yilan-sync-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("image.bmp")
        let replacement = dir.appendingPathComponent(".replacement.bmp")
        let date = Date(timeIntervalSince1970: 1_794_000_000)
        for (file, width, height) in [(url, 4, 8), (replacement, 8, 4)] {
            let dest = try #require(CGImageDestinationCreateWithURL(file as CFURL, UTType.bmp.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, pixel(width, height), nil)
            try #require(CGImageDestinationFinalize(dest))
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }

        let model = BrowserModel(settings: AppSettings(defaults: freshDefaults()),
                                 recents: RecentFolders(defaults: freshDefaults()), pipeline: ImagePipeline())
        model.apply(try FolderScanner.open(url))
        let old = try #require(model.current)
        try #require(await waitUntil { isFullyShown(model, old) })
        #expect(model.displayed?.pixelSize == CGSize(width: 4, height: 8))
        let thumbs = ThumbnailStore()
        #expect(await thumbs.thumbnail(for: old)?.image?.width == 4)
        // 保持旧文件存在，确保文件系统不会重用其编号。
        try fm.moveItem(at: url, to: dir.appendingPathComponent(".original.bmp"))
        try fm.moveItem(at: replacement, to: url)
        let updated = try FolderScanner.scan(folder: dir)
        let current = try #require(updated.first)
        try #require(current.fileID != old.fileID)
        try #require(current.fileSize == old.fileSize && current.modificationDate == old.modificationDate)

        model.applySync(updated)
        try #require(await waitUntil { isFullyShown(model, current) })
        #expect(model.displayed?.pixelSize == CGSize(width: 8, height: 4))
        #expect(await thumbs.thumbnail(for: current)?.image?.width == 8)
        // 新内存缓存也应从磁盘读到新版本，而不是旧缩略图。
        #expect(await ThumbnailStore().thumbnail(for: current)?.image?.width == 8)
    }

    @Test("0 → 最后 → 0 快速切换：最后停在第一张的完整解码上")
    func zeroLastZero() async {
        let fake = FakeDecoder()
        await fake.setDelay(.milliseconds(30))
        let (model, items, _) = makeModel(fake)
        model.select(items.count - 1)
        model.select(0)
        #expect(await waitUntil { isFullyShown(model, items[0]) })
        // 来回再切几次
        for _ in 0..<5 {
            model.last()
            try? await Task.sleep(for: .milliseconds(5))
            model.first()
        }
        #expect(await waitUntil { isFullyShown(model, items[0]) })
        try? await Task.sleep(for: .milliseconds(100))
        #expect(isFullyShown(model, items[0]))
    }

    @Test("按旧位置算的取消误伤当前图片的解码：仍然会显示出来")
    func staleCancelDoesNotStick() async {
        let fake = FakeDecoder()
        let (model, items, p) = makeModel(fake)
        #expect(await waitUntil { isFullyShown(model, items[0]) })
        let target = items[items.count - 1]
        await fake.block(target.url)
        model.last()
        #expect(await waitUntil { await fake.callCount(target.url) == 1 })
        // 模拟停在第一张时发出、但晚到的 cancelAll
        await p.cancelAll(except: Set(items[0...2].map(\.url)))
        await fake.release(target.url)
        #expect(await waitUntil { isFullyShown(model, target) })
    }
}

// MARK: - 缩略图磁盘缓存清理

@Suite("缩略图磁盘缓存清理")
struct ThumbnailPruneTests {
    @Test("删掉 90 天前的；超过上限时从最旧的删")
    func prune() throws {
        let dir = URL(fileURLWithPath: "/tmp/yilan-thumbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date()
        let ages: [(String, Double)] = [("old", 100), ("a", 3), ("b", 2), ("c", 1)]
        for (name, days) in ages {
            let url = dir.appendingPathComponent("\(name).jpg")
            try Data(repeating: 1, count: 100_000).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-days * 86400)], ofItemAtPath: url.path)
        }
        let removed = ThumbnailGenerator.prune(directory: dir, limit: 250_000, now: now)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        #expect(removed == 2)
        #expect(left == ["b.jpg", "c.jpg"])
    }

    @Test("用到的缓存会更新时间，不会被当成旧的删掉")
    func touch() throws {
        let dir = URL(fileURLWithPath: "/tmp/yilan-thumbs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("x.jpg")
        try Data([1]).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-200 * 86400)], ofItemAtPath: url.path)
        ThumbnailGenerator.touch(url)
        #expect(ThumbnailGenerator.prune(directory: dir) == 0)
    }
}
