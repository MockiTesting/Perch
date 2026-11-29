import AppKit
import Quartz

/// 暂存区文件操作菜单：右键是唯一入口（菜单栏里的「暂存区文件」子菜单已移除，
/// 两处原本是同一份菜单，没必要留两个入口）。
///
/// 作用范围完全由选中决定，不再每次都拿整堆文件开刀：
/// - 堆叠态不能选文件 → 不弹菜单；
/// - 放大态但没选中 → 不弹菜单；
/// - 选中 1 个 → 快速查看 / 在 Finder 中显示 / 复制到剪贴板 / 移出暂存区（都只针对它）；
/// - 选中多个 → 复制到剪贴板 / 移出暂存区（针对整组选中）。
/// 旧实现里快速查看、Finder、复制一律取 `store.items` 全量，等于「永远是整堆」，
/// 选中非首项时还会对错文件生效 —— 这是本轮修掉的核心问题。
@MainActor
final class ShelfServicesController: NSObject {
    private let store: ShelfStore
    private var quickLookSource: QuickLookDataSource?

    init(store: ShelfStore) {
        self.store = store
        super.init()
    }

    /// 菜单作用对象：只有放大态且有选中时才有值。
    private var targets: [ShelfItem] {
        guard store.presentation.isExpanded, !store.selection.isEmpty else { return [] }
        return store.items.filter { store.selection.contains($0.id) }
    }

    /// 右键菜单。返回 nil 表示此处不该有菜单（AppKit 会当作没有菜单处理）。
    func contextMenu() -> NSMenu? {
        let targets = targets
        guard !targets.isEmpty else { return nil }
        let urls = existingURLs(of: targets)

        let menu = NSMenu()
        // 不附加第三方上下文菜单插件，也不让系统再挂一份「服务」子菜单。
        menu.allowsContextMenuPlugIns = false

        if targets.count == 1 {
            let quickLook = makeItem("快速查看", #selector(quickLookSelection))
            quickLook.isEnabled = !urls.isEmpty
            menu.addItem(quickLook)

            let finder = makeItem("在 Finder 中显示", #selector(revealSelectionInFinder))
            finder.isEnabled = !urls.isEmpty
            menu.addItem(finder)

            menu.addItem(.separator())
        }

        let copy = makeItem("复制到剪贴板", #selector(copySelectionToClipboard))
        copy.isEnabled = !urls.isEmpty
        menu.addItem(copy)

        menu.addItem(makeItem("移出暂存区", #selector(removeSelectionFromShelf)))
        return menu
    }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    /// 只取磁盘上还在的文件：失效/未就绪的条目参与菜单没有意义。
    private func existingURLs(of items: [ShelfItem]) -> [URL] {
        items.compactMap(\.url).filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private var selectedURLs: [URL] {
        existingURLs(of: targets)
    }

    // MARK: - 菜单动作（全部按当前选中）

    @objc private func quickLookSelection() {
        presentQuickLook(selectedURLs)
    }

    @objc private func revealSelectionInFinder() {
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    @objc private func copySelectionToClipboard() {
        copyToPasteboard(selectedURLs)
    }

    @objc private func removeSelectionFromShelf() {
        store.removeSelection()
    }

    // MARK: - 其它入口复用

    /// 供键盘（空格）等入口复用。
    func presentQuickLook(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        // QLPreviewPanel.dataSource 是 unowned(unsafe)，必须自己持有数据源，
        // 否则面板打开后数据源立刻被释放（旧实现就是每次快速查看都空面板）。
        let source = QuickLookDataSource(urls: urls)
        quickLookSource = source
        let panel = QLPreviewPanel.shared()
        panel?.dataSource = source
        panel?.makeKeyAndOrderFront(nil)
    }

    /// 供键盘（⌘C）复用。
    func copyToPasteboard(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls as [NSURL])
    }
}

/// Quick Look 数据源。
final class QuickLookDataSource: NSObject, QLPreviewPanelDataSource {
    let urls: [URL]
    init(urls: [URL]) { self.urls = urls }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        urls[index] as NSURL
    }
}
