import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 在 ImageIO 无法直接读取 RAW 预览时，查找文件内完整的 JPEG。
enum EmbeddedRawPreview {
    private static let blockSize = 256 * 1024
    private static let headLimit = 64 * 1024 * 1024
    private static let tailLimit = 16 * 1024 * 1024
    private static let jpegLimit = 32 * 1024 * 1024
    private static let headerLimit = 256 * 1024
    private static let headerAttempts = 96
    private static let decodeAttempts = 6
    private static let minimumArea = 200 * 150
    private static let maximumArea = 120_000_000
    private static let jpegStart = Data([0xFF, 0xD8, 0xFF])

    private struct Candidate {
        let offset: Int
        let scanOffset: Int
        let area: Int
    }

    static func decode(_ url: URL, maxPixel: Int) throws -> CGImage? {
        try Task.checkCancellation()
        guard maxPixel > 0 else { return nil }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let byteCount = try handle.seekToEnd()
        guard let size = Int(exactly: byteCount), size >= 12 else { return nil }
        var reader = Reader(handle: handle, size: size)
        // 文件开头是 JPEG 时，这通常是一张扩展名标错的照片。
        guard try reader.read(at: 0, count: jpegStart.count) != jpegStart else { return nil }
        let candidates = try findCandidates(&reader)
        var remaining = 64 * 1024 * 1024
        for candidate in candidates.prefix(decodeAttempts) {
            try Task.checkCancellation()
            let limit = candidate.offset + min(remaining, jpegLimit, size - candidate.offset)
            let scanStart = candidate.offset + candidate.scanOffset
            guard scanStart < limit else { continue }
            let end = try endOfJPEG(&reader, from: scanStart, before: limit)
            remaining -= (end ?? limit) - candidate.offset
            guard let end, let data = try reader.read(at: candidate.offset, count: end - candidate.offset),
                  data.count == end - candidate.offset else { continue }

            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, options),
                  CGImageSourceGetType(source) as String? == UTType.jpeg.identifier else { continue }
            let thumbnailOptions = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: min(maxPixel, 16_384),
            ] as CFDictionary
            if let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions),
               CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete {
                try Task.checkCancellation()
                return image
            }
        }
        try Task.checkCancellation()
        return nil
    }

    private static func findCandidates(_ reader: inout Reader) throws -> [Candidate] {
        var result: [Candidate] = []
        var attempts = 0
        let firstEnd = min(reader.size, headLimit)
        let tailStart = max(firstEnd, reader.size - tailLimit)
        for range in [0..<firstEnd, tailStart..<reader.size] {
            var offset = range.lowerBound
            while offset < range.upperBound && attempts < headerAttempts {
                try Task.checkCancellation()
                // 多读两个字节，避免 JPEG 起始标记跨缓冲块时漏掉。
                let desiredStep = min(blockSize, range.upperBound - offset)
                guard let block = try reader.read(at: offset, count: desiredStep + 2), !block.isEmpty else { break }
                let step = min(desiredStep, max(1, block.count - 2))
                var index = block.startIndex
                while attempts < headerAttempts,
                      let hit = block.range(of: jpegStart, in: index..<block.endIndex),
                      hit.lowerBound < step {
                    let start = offset + hit.lowerBound
                    attempts += 1
                    if let data = try reader.read(at: start, count: headerLimit),
                       let info = header(data), info.area >= minimumArea {
                        result.append(Candidate(offset: start, scanOffset: info.scanOffset, area: info.area))
                    }
                    index = hit.lowerBound + 2
                }
                offset += step
            }
        }
        return result.sorted { $0.area == $1.area ? $0.offset < $1.offset : $0.area > $1.area }
    }

    private static func header(_ bytes: Data) -> (area: Int, scanOffset: Int)? {
        var cursor = 2
        var area = 0
        while cursor + 3 < bytes.count {
            guard bytes[cursor] == 0xFF else { return nil }
            repeat { cursor += 1 } while cursor < bytes.count && bytes[cursor] == 0xFF
            guard cursor + 2 < bytes.count else { return nil }
            let marker = bytes[cursor]
            let length = Int(bytes[cursor + 1]) * 256 + Int(bytes[cursor + 2])
            guard length >= 2, cursor + 1 + length <= bytes.count else { return nil }
            switch marker {
            case 0xC0...0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF:
                guard length >= 8 else { return nil }
                let height = Int(bytes[cursor + 4]) * 256 + Int(bytes[cursor + 5])
                let width = Int(bytes[cursor + 6]) * 256 + Int(bytes[cursor + 7])
                guard width > 0, height > 0, width * height <= maximumArea else { return nil }
                area = width * height
            case 0xDA:
                return area > 0 ? (area, cursor + 1 + length) : nil
            case 0xC4, 0xCC, 0xDB, 0xDD, 0xE0...0xEF, 0xFE:
                break
            default:
                return nil
            }
            cursor += 1 + length
        }
        return nil
    }

    /// 跳过熵编码里的转义字节以及扫描之间的段，找到这张 JPEG 自己的结束标记。
    private static func endOfJPEG(_ reader: inout Reader, from start: Int, before limit: Int) throws -> Int? {
        var cursor = start
        while let prefix = try reader.nextMarker(from: cursor, before: limit) {
            var markerOffset = prefix + 1
            while markerOffset < limit, try reader.byte(at: markerOffset) == 0xFF { markerOffset += 1 }
            guard markerOffset < limit, let marker = try reader.byte(at: markerOffset) else { return nil }
            cursor = markerOffset + 1
            switch marker {
            case 0xD9:
                return cursor
            case 0xD8:
                return nil
            case 0x00, 0xD0...0xD7:
                continue
            default:
                guard cursor + 1 < limit, let high = try reader.byte(at: cursor),
                      let low = try reader.byte(at: cursor + 1) else { return nil }
                let length = Int(high) * 256 + Int(low)
                guard length >= 2, length <= limit - cursor else { return nil }
                cursor += length
            }
        }
        return nil
    }

    private struct Reader {
        let handle: FileHandle
        let size: Int
        private var windowStart = 0
        private var window = Data()

        init(handle: FileHandle, size: Int) {
            self.handle = handle
            self.size = size
        }

        func read(at offset: Int, count: Int) throws -> Data? {
            guard offset < size else { return nil }
            try Task.checkCancellation()
            try handle.seek(toOffset: UInt64(offset))
            return try handle.read(upToCount: min(count, size - offset))
        }

        mutating func byte(at offset: Int) throws -> UInt8? {
            try loadWindow(at: offset)
            guard offset >= windowStart, offset - windowStart < window.count else { return nil }
            return window[offset - windowStart]
        }

        mutating func nextMarker(from offset: Int, before limit: Int) throws -> Int? {
            var cursor = offset
            while cursor < limit {
                try loadWindow(at: cursor)
                let length = min(limit - cursor, window.count - (cursor - windowStart))
                guard length > 0 else { return nil }
                let match = window.withUnsafeBytes { pointer -> Int? in
                    guard let base = pointer.baseAddress,
                          let hit = memchr(base + (cursor - windowStart), 0xFF, length) else { return nil }
                    return windowStart + base.distance(to: UnsafeRawPointer(hit))
                }
                if let match { return match }
                cursor += length
            }
            return nil
        }

        private mutating func loadWindow(at offset: Int) throws {
            guard offset < windowStart || offset - windowStart >= window.count else { return }
            windowStart = offset
            window = try read(at: offset, count: blockSize) ?? Data()
        }
    }
}
