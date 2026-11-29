import AppKit
import SwiftUI

/// 拖拽作用域：整堆（堆叠态）或单个条目（网格/列表）。
///
/// 结构对齐 `ShelfDragScope`：作用域只管「这次按下属于谁」，
/// 真正拖出哪些文件由 store 决定 —— 被按下的条目**已在多选集合里**时，
/// 一次拖出全部选中项，这也是 Finder 的行为。
enum ShelfDragScope: Equatable {
    case all
    case item(UUID)
}

/// 单元格/堆叠的拖出区域。
///
/// 为什么整块单元格都交给原生视图，而不是只在图标上挂一个 NSView：
/// SwiftUI 的 `.onTapGesture` / `.contentShape` 会为宿主视图安装手势识别器，
/// 与子 NSView 的 mouseDown/mouseDragged 争夺同一次按下事件，多个单元格时
/// 更容易出现「按下去没反应」。这里把命中、选中、双击、拖出全部收进 AppKit，
/// 单元格内部不再挂任何 SwiftUI 手势。
struct DraggableFileView<Content: View>: NSViewRepresentable {
    let store: ShelfStore
    let scope: ShelfDragScope
    let settings: AppSettings
    @ViewBuilder var content: () -> Content

    func makeNSView(context: Context) -> FileDragView<Content> {
        FileDragView(store: store, scope: scope, settings: settings, content: content())
    }

    func updateNSView(_ view: FileDragView<Content>, context: Context) {
        view.host.rootView = content()
        view.scope = scope
        view.settings = settings
    }
}

@MainActor
final class FileDragView<Content: View>: NSView, NSDraggingSource {
    let host: NSHostingView<Content>
    let store: ShelfStore
    var scope: ShelfDragScope
    var settings: AppSettings

    private var mouseDownEvent: NSEvent?
    private var activeItems: [ShelfItem] = []
    private var hasStarted = false
    private var movingOriginals = false

    private var itemID: UUID? {
        if case .item(let id) = scope { return id }
        return nil
    }

    init(store: ShelfStore, scope: ShelfDragScope, settings: AppSettings, content: Content) {
        self.store = store
        self.scope = scope
        self.settings = settings
        self.host = NSHostingView(rootView: content)
        super.init(frame: .zero)
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        host.focusRingType = .none
        focusRingType = .none
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 面板是无边框浮窗：默认 `true` 会让按下变成「拖动整个窗口」，
    /// 于是文件永远拖不出去（且看起来像「按了没反应」）。
    override var mouseDownCanMoveWindow: Bool { false }

    /// 整块区域归自己，内嵌的宿主视图不参与命中 —— 否则 SwiftUI 会把点击吞掉。
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview else { return bounds.contains(point) ? self : nil }
        return bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - 鼠标

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        hasStarted = false
        movingOriginals = false
        guard let itemID else { return }
        // 双击打开：必须在按下时就判定，否则会被后续的拖拽/点选吞掉。
        if event.clickCount == 2 {
            store.open(itemID)
            mouseDownEvent = nil
            return
        }
        // 已选中且无修饰键时**不收缩选区**：否则多选后一按就只剩一个，
        // 多文件拖出永远没有机会发生。收缩留给 mouseUp（真正没拖动时再做）。
        if event.modifierFlags.contains(.command) {
            store.select(itemID, extending: true)
        } else if !store.selection.contains(itemID) {
            store.select(itemID, extending: false)
        }
    }

    /// 右键：命中的条目不在选区里时先把它变成唯一选中，菜单里的动作才会落在
    /// 「你右键的那个文件」上（Finder 同款）。命中已在选区内的条目时保留整组选中，
    /// 右键不破坏多选。选区改完再走原生响应链，菜单在弹出那一刻才构造，
    /// 因此读到的就是刚定下的选区。
    override func rightMouseDown(with event: NSEvent) {
        if let itemID, !store.selection.contains(itemID) {
            store.select(itemID, extending: false)
        }
        super.rightMouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        // 4pt 起步门槛：手指轻微抖动不该起一次拖拽会话。
        guard !hasStarted, let initial = mouseDownEvent,
              hypot(event.locationInWindow.x - initial.locationInWindow.x,
                    event.locationInWindow.y - initial.locationInWindow.y) >= 4 else { return }

        // 按文件名排序：多文件落进 Finder 图标视图时会自动排开，而不是叠成一点。
        let entries = store.dragItems(for: scope)
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        guard !entries.isEmpty else { return }

        movingOriginals = isMoveRequested(event)
        let origin = convert(event.locationInWindow, from: nil)
        // 所有影像用**同一个** frame 居中在光标处，再由
        // `draggingFormation = .pile` 让系统叠成一堆 —— 多文件时系统会自动
        // 在右侧画一个红色数字角标（Finder 同款）。
        // 之前用 72pt 网格散开 + `.none`，看起来是几个图标被甩出去，很乱。

        let draggingItems = entries.compactMap { entry -> NSDraggingItem? in
            guard let url = entry.url, FileManager.default.fileExists(atPath: url.path) else { return nil }
            // 复制与移动都用普通文件 URL，由 Finder 执行真正的搬运。
            // 不用 NSFilePromiseProvider：承诺要求我们自己把文件写到 Finder 指定的位置，
            // 而 Finder 会先按「目标目录里已有的同名文件」给出「name 2」这样的新名字，
            // 于是把文件拖回它自己所在的目录时会变成一次静默重命名。
            // 交给 Finder 之后，同目录移动是它自己的空操作规则，落地效果与系统一致。
            let draggingItem = NSDraggingItem(pasteboardWriter: url as NSURL)
            let size = Self.fitted(entry.icon, in: 64)
            draggingItem.setDraggingFrame(
                CGRect(x: origin.x - size.width / 2,
                       y: origin.y - size.height / 2,
                       width: size.width, height: size.height),
                contents: entry.icon)
            return draggingItem
        }
        guard !draggingItems.isEmpty else { return }

        // 移动语义下少一个文件就不能只移一半，整次取消。
        if movingOriginals, draggingItems.count != entries.count {
            movingOriginals = false
            store.showNotice("部分文件不可用，移动已取消")
            return
        }

        hasStarted = true
        activeItems = entries
        store.isDraggingOut = true
        let session = beginDraggingSession(with: draggingItems, event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .pile
    }

    /// 图标按最长边缩进指定方框，保持原始宽高比。
    private static func fitted(_ image: NSImage?, in box: CGFloat) -> NSSize {
        guard let size = image?.size, size.width > 0, size.height > 0 else {
            return NSSize(width: box, height: box)
        }
        let scale = box / max(size.width, size.height)
        return NSSize(width: size.width * scale, height: size.height * scale)
    }

    override func mouseUp(with event: NSEvent) {
        let modifiers = mouseDownEvent?.modifierFlags ?? event.modifierFlags
        mouseDownEvent = nil
        guard !hasStarted, let itemID else { return }
        // 带修饰键的按下已经在 mouseDown 里处理成多选语义，抬起时不要再收缩。
        guard modifiers.intersection([.command, .shift]).isEmpty else { return }
        guard event.clickCount < 2 else { return }
        store.select(itemID, extending: false)
    }

    /// 是否请求「移动」：默认复制，按住配置的修饰键翻转。
    private func isMoveRequested(_ event: NSEvent) -> Bool {
        let held = event.modifierFlags.contains(settings.moveShortcut.modifier.flag)
        return held ? !settings.moveShortcut.defaultIsMove : settings.moveShortcut.defaultIsMove
    }

    override func accessibilityPerformPress() -> Bool {
        guard let itemID else { return false }
        store.select(itemID, extending: false)
        return true
    }

    // MARK: - NSDraggingSource

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? (movingOriginals ? .move : .copy) : []
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { movingOriginals }

    func draggingSession(_ session: NSDraggingSession,
                         endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        // AppKit 的约定：`operation` 为空 = 这次拖拽被取消（Esc / 落点拒绝 / 丢在空白处），
        // 什么都没发生，暂存区一律不动。这也是 AppKit 的通行判据。
        let accepted = !operation.isEmpty
        let dragged = activeItems
        let wasMove = movingOriginals
        store.isDraggingOut = false
        activeItems.removeAll()
        mouseDownEvent = nil
        movingOriginals = false
        hasStarted = false
        store.finishDragOut(dragged,
                            accepted: accepted,
                            wasMove: wasMove,
                            removeAfterDragOut: settings.removeAfterDragOut)
        store.onDragOutCompleted?(operation)
    }
}

