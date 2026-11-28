import AppKit
import Foundation
import Testing
@testable import Yilan

@Suite("拷贝文件")
@MainActor
struct FileCopyTests {
    @Test("剪贴板存入文件 URL，粘贴接收端能读取原文件；失败不清空剪贴板")
    func fileURLRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yilan-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("照片 空格.jpg")
        let bytes = Data("original".utf8)
        try bytes.write(to: url)
        let item = try #require(FolderScanner.item(at: url))
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = BrowserModel.shared
        #expect(model.copyFile(item, to: board))
        let restored = try #require(board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])?.first as? URL)
        #expect(try Data(contentsOf: restored) == bytes)
        let changeCount = board.changeCount
        try FileManager.default.removeItem(at: url)
        #expect(!model.copyFile(item, to: board))
        #expect(board.changeCount == changeCount)
    }
}
