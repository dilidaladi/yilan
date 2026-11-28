import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Yilan

@Suite("轻编辑与副本保存")
struct PhotoEditTests {
    private func withSource(opaque: Bool = false) throws -> (URL, URL) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("yilan-edit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("source.png")
        let ctx = try #require(CGContext(data: nil, width: 80, height: 60, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        if opaque {
            ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.65, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 80, height: 60))
        }
        ctx.setFillColor(red: 0.8, green: 0.05, blue: 0.2, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        let writer = try #require(CGImageDestinationCreateWithURL(source as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(ctx.makeImage()), nil)
        try #require(CGImageDestinationFinalize(writer))
        return (folder, source)
    }

    @Test("正负角度都裁掉空角，原图和已有副本保持逐字节一致")
    func straightenExportsOpaqueCopies() throws {
        let (folder, source) = try withSource(opaque: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try Data(contentsOf: source)
        let first = try PhotoEdit(straightenDegrees: 10).export(source, format: .png)
        let firstBytes = try Data(contentsOf: first)
        let second = try PhotoEdit(straightenDegrees: -10).export(source, format: .png)
        #expect(first != source && second != source && second != first)
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: first) == firstBytes)

        for copy in [first, second] {
            let image = try PhotoEdit.preview(copy).image
            #expect(image.width == 63 && image.height == 47)
            let ctx = try #require(CGContext(data: nil, width: image.width, height: image.height,
                                            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let rgba = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
            #expect((0..<image.height).allSatisfy { row in
                (0..<image.width).allSatisfy { column in rgba[row * ctx.bytesPerRow + column * 4 + 3] == 255 }
            })
        }
    }

    @Test("拉直可叠加转向、手动裁切和缩放后导出 JPEG")
    func straightenCombinesWithOtherEdits() throws {
        let (folder, source) = try withSource(opaque: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let edit = PhotoEdit(turns: 1, crop: CGRect(x: 0.5, y: 0, width: 0.5, height: 1),
                             percent: 50, straightenDegrees: 45)
        let jpeg = try edit.export(source, format: .jpg)
        let image = try #require(CGImageSourceCreateWithURL(jpeg as CFURL, nil))
        #expect(CGImageSourceGetType(image) as String? == UTType.jpeg.identifier)
        // 转向后的 60×80 先收为 35×46，右半幅占 18×46 个像素，最后按 50% 导出。
        #expect(try PhotoEdit.preview(jpeg).size == CGSize(width: 9, height: 23))
    }

    @Test("窄到无法保留完整像素时禁止导出，归零恢复尺寸")
    func thinImageResets() {
        let input = CGSize(width: 100, height: 1)
        var edit = PhotoEdit(straightenDegrees: 45)
        #expect(!edit.allowsOutput(input))
        edit.straightenDegrees = 0
        #expect(edit.outputSize(input) == input)
    }

    @Test("裁切、旋转、缩小后导出；重复保存不覆盖源文件和旧副本")
    func exportsUniqueCopies() throws {
        let (folder, source) = try withSource()
        defer { try? FileManager.default.removeItem(at: folder) }
        let original = try Data(contentsOf: source)
        var edit = PhotoEdit(crop: CGRect(x: 0, y: 0, width: 0.5, height: 1), percent: 50)
        edit.rotateRight()
        let first = try edit.export(source, format: .png)
        let firstBytes = try Data(contentsOf: first)
        let second = try edit.export(source, format: .png)
        #expect(first != source && first != second)
        #expect(try Data(contentsOf: source) == original)
        #expect(try Data(contentsOf: first) == firstBytes)
        #expect(try PhotoEdit.preview(first).size == CGSize(width: 30, height: 20))
        #expect(second.deletingPathExtension().lastPathComponent.hasSuffix(" 2"))
        // 左半幅有色、右半幅透明。右转后裁出的上半幅应当全是不透明像素。
        let cropped = try PhotoEdit.preview(first).image
        let ctx = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let rgba = try #require(ctx.data).assumingMemoryBound(to: UInt8.self)
        #expect(rgba[0] > 140 && rgba[3] == 255)
    }

    @Test("越界输出被拒绝，不创建副本")
    func rejectsUnsupportedSize() throws {
        let (folder, source) = try withSource()
        defer { try? FileManager.default.removeItem(at: folder) }
        let edit = PhotoEdit(percent: 201)
        #expect(throws: PhotoEdit.Failure.self) { try edit.export(source, format: .jpg) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["source.png"])
    }

    @Test("JPEG 副本可读，旋转后宽高交换")
    func jpegCopy() throws {
        let (folder, source) = try withSource()
        defer { try? FileManager.default.removeItem(at: folder) }
        let copy = try PhotoEdit(turns: 1).export(source, format: .jpg)
        let opened = try #require(CGImageSourceCreateWithURL(copy as CFURL, nil))
        #expect(CGImageSourceGetType(opened) as String? == UTType.jpeg.identifier)
        #expect(try PhotoEdit.preview(copy).size == CGSize(width: 60, height: 80))
    }

    @Test("EXIF 方向在预览与副本中一致")
    func keepsDisplayedOrientation() throws {
        let (folder, source) = try withSource()
        defer { try? FileManager.default.removeItem(at: folder) }
        let rotated = folder.appendingPathComponent("camera.jpg")
        let image = try PhotoEdit.preview(source).image
        let writer = try #require(CGImageDestinationCreateWithURL(rotated as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        #expect(try PhotoEdit.preview(rotated).size == CGSize(width: 60, height: 80))
        let copy = try PhotoEdit().export(rotated, format: .png)
        #expect(try PhotoEdit.preview(copy).size == CGSize(width: 60, height: 80))
    }
}
