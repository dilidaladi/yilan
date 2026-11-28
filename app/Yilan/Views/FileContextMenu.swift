import AppKit
import SwiftUI

/// 缩略图菜单始终操作右键指向的文件，不使用可能仍指向另一张的当前选择。
struct FileContextMenu: View {
    let item: MediaItem
    let model: BrowserModel

    private var available: Bool { model.allItems.contains(item) && model.pendingDelete == nil && !model.trashBusy }

    private func select(_ action: () -> Void) {
        guard available, let index = model.items.firstIndex(of: item) else { return }
        model.select(index)
        action()
    }

    var body: some View {
        Group {
            Button("拷贝文件") {
                if model.copyFile(item) { model.showToast(symbol: "doc.on.doc", text: String(localized: "已拷贝")) }
            }
            Button("拷贝文件路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.path, forType: .string)
            }
            Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
            Divider()
            Button("信息") { select { model.setInfoVisible(true) } }
            Button("向右旋转") { select { model.rotate(1) } }
            Button("轻编辑…") { select { model.requestPhotoEdit() } }
                .disabled(item.format != .standard)
            Divider()
            Button("移到废纸篓") {
                select {
                    if model.video.isPlaying { model.video.pause() }
                    model.deleteDontAsk = false
                    model.pendingDelete = item
                }
            }
        }
        .disabled(!available)
    }
}
