import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Yilan

@Suite("RAW 内嵌 JPEG 提取")
struct EmbeddedRawPreviewTests {
    @Test("选取最大预览，保留 JPEG 方向并限制输出尺寸")
    func choosesLargestWithOrientation() throws {
        let smaller = try jpeg(width: 300, height: 210)
        let larger = try jpeg(width: 560, height: 320, orientation: 6)
        var bytes = Data(repeating: 0x27, count: 256 * 1024 - 1 - smaller.count - 37)
        // 让最大的 JPEG 的开头跨过读取块边界。
        bytes.append(smaller)
        bytes.append(Data(repeating: 0x27, count: 37))
        bytes.append(larger)
        try withContainer(bytes) { url in
            let preview = try #require(try EmbeddedRawPreview.decode(url, maxPixel: 280))
            #expect(preview.width == 160 && preview.height == 280)
        }
    }

    @Test("跳过缺少结束标记的 JPEG，继续尝试较小的完整预览")
    func skipsIncompleteCandidate() throws {
        let truncated = try jpeg(width: 800, height: 600).dropLast(2)
        let good = try jpeg(width: 320, height: 220)
        var bytes = Data([0x44, 0x55, 0x66, 0x77])
        bytes.append(truncated)
        bytes.append(Data([0x27, 0x27, 0x27]))
        bytes.append(good)
        try withContainer(bytes) { url in
            let preview = try #require(try EmbeddedRawPreview.decode(url, maxPixel: 1000))
            #expect(preview.width == 320 && preview.height == 220)
        }
    }

    @Test("只有低分辨率缩略图时不把它当作预览")
    func ignoresTinyThumbnails() throws {
        var bytes = Data([0x44, 0x55, 0x66, 0x77])
        bytes.append(try jpeg(width: 160, height: 120))
        try withContainer(bytes) { url in
            let preview = try EmbeddedRawPreview.decode(url, maxPixel: 1200)
            #expect(preview == nil)
        }
    }

    @Test("扩展名标成 RAW 的 JPEG 不是内嵌预览")
    func ignoresMislabeledJPEG() throws {
        try withContainer(jpeg(width: 600, height: 400)) { url in
            let preview = try EmbeddedRawPreview.decode(url, maxPixel: 1200)
            #expect(preview == nil)
        }
    }

    private func withContainer(_ bytes: Data, _ body: (URL) throws -> Void) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("yilan-preview-\(UUID().uuidString)").appendingPathExtension("nef")
        defer { try? FileManager.default.removeItem(at: url) }
        try bytes.write(to: url)
        try body(url)
    }

    private func jpeg(width: Int, height: Int, orientation: Int = 1) throws -> Data {
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                        bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(red: 0.2, green: 0.7, blue: 0.4, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = try #require(ctx.makeImage())
        let buffer = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(buffer, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        return buffer as Data
    }
}
