import AppKit
import Observation
import SwiftUI

/// 顶部投放区的界面状态（每块屏幕一份）。
@Observable @MainActor
final class TopDropState {
    /// 光标是否正压在投放区上（决定高亮）。
    var isTargeted = false
    /// 是否显示提示条。暂存区已经在顶部展开时只藏提示条，**投放能力保留**。
    var showsHint = true
}

/// 顶部投放区：拖拽期间在屏幕顶部出现的**真实投放目标**。
///
/// 旧实现有两个硬伤，正好对应「拖到顶部没反应、松手被 Edge 吃掉」：
///  1. 提示条是 `ignoresMouseEvents = true` 的纯装饰，不注册拖放。松手时事件落到
///     下面的应用上（把 .dmg 拖到 Edge 顶部，Edge 会直接把文件打开）。
///  2. 真正负责唤出暂存区的是一条 24pt 高的几何热区，命中后窗口开在**光标下方 12pt**，
///     光标其实在窗口外面，原地松手同样落空。
///
/// 现在：悬停 120 ms 就在顶部展开暂存区（悬停停留即触发），
/// 同时提示条自身也注册了拖放——松手即入库，不再依赖「把文件再拖进弹出的面板」。
@MainActor
final class TopDropZone {
    /// 悬停到投放区（用于在顶部展开暂存区）。
    var onHover: ((CGPoint) -> Void)?
    /// 文件在投放区松手（已入库，用于把暂存区开在附近）。
    var onReceive: ((CGPoint) -> Void)?

    private let store: ShelfStore
    private var entries: [Entry] = []

    var isActive: Bool { !entries.isEmpty }

    init(store: ShelfStore) { self.store = store }

    /// 在给定屏幕的顶部各放一个投放区（铺满所有屏幕，跨屏拖动才不会断）。
    func show(on screens: [NSScreen]) {
        hide()
        for screen in screens {
            entries.append(Entry(rect: ScreenGeometry.topDropZoneRect(on: screen), zone: self))
        }
    }

    /// 只藏提示条、保留窗口：暂存区已经在顶部展开时若把投放目标一起撤掉，
    /// 光标还停在顶部的情况下松手又会落到下面的应用上。
    func setHintVisible(_ visible: Bool) {
        for entry in entries { entry.state.showsHint = visible }
    }

    func hide() {
        for entry in entries { entry.close() }
        entries.removeAll()
    }

    fileprivate func hovered(at point: CGPoint) {
        onHover?(point)
    }

    fileprivate func dropped(_ info: NSDraggingInfo) -> Bool {
        let point = NSEvent.mouseLocation
        guard store.receive(info) else { return false }
        onReceive?(point)
        return true
    }

    // MARK: - 每屏一个投放窗口

    @MainActor
    private final class Entry {
        let panel: NSPanel
        let state = TopDropState()

        init(rect: CGRect, zone: TopDropZone) {
            let panel = NSPanel(contentRect: rect,
                                styleMask: [.nonactivatingPanel, .borderless],
                                backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none
            // 必须接收鼠标事件：提示条本身就是投放目标（旧实现这里是 true，纯装饰）。
            panel.ignoresMouseEvents = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            self.panel = panel

            let target = TopDropTargetView(state: state)
            target.onHover = { [weak zone] point in zone?.hovered(at: point) }
            target.onDrop = { [weak zone] info in zone?.dropped(info) ?? false }
            panel.contentView = target
            panel.orderFrontRegardless()
        }

        func close() {
            panel.orderOut(nil)
            panel.contentView = nil
        }
    }
}

// MARK: - 投放视图

private final class TopDropTargetView: NSView {
    private let state: TopDropState
    private var dwell: Task<Void, Never>?

    var onHover: ((CGPoint) -> Void)?
    var onDrop: ((NSDraggingInfo) -> Bool)?

    /// 悬停多久在顶部展开暂存区（取 120 ms，略快于常见的 150 ms）。
    private static let dwellMilliseconds = 120

    init(state: TopDropState) {
        self.state = state
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL])
        registerForDraggedTypes(NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })

        let host = NSHostingView(rootView: TopDropHintView(state: state))
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.trailingAnchor.constraint(equalTo: trailingAnchor),
            host.topAnchor.constraint(equalTo: topAnchor),
            host.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 只接文件（含文件承诺），文本/链接拖拽放行给下面的应用。
    private func accepts(_ info: NSDraggingInfo) -> Bool {
        let pasteboard = info.draggingPasteboard
        if pasteboard.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) {
            return true
        }
        return NSFilePromiseReceiver.readableDraggedTypes.contains {
            pasteboard.availableType(from: [NSPasteboard.PasteboardType($0)]) != nil
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender) else { return [] }
        state.isTargeted = true
        dwell?.cancel()
        dwell = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Self.dwellMilliseconds))
            guard !Task.isCancelled, let self else { return }
            self.onHover?(NSEvent.mouseLocation)
        }
        return .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard accepts(sender) else { return [] }
        state.isTargeted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dwell?.cancel()
        state.isTargeted = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        dwell?.cancel()
        state.isTargeted = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        accepts(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dwell?.cancel()
        state.isTargeted = false
        return onDrop?(sender) ?? false
    }
}

// MARK: - 提示条

private struct TopDropHintView: View {
    let state: TopDropState

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if state.showsHint {
                hint
                    .padding(.bottom, 9)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if state.isTargeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.9), lineWidth: 2)
                    .padding(3)
            }
        }
        .animation(.easeOut(duration: 0.15), value: state.isTargeted)
        .animation(.easeOut(duration: 0.12), value: state.showsHint)
        .allowsHitTesting(false)
    }

    private var hint: some View {
        HStack(spacing: 6) {
            Image(systemName: state.isTargeted ? "tray.and.arrow.down.fill" : "arrow.down.to.line")
                .font(.system(size: 12, weight: .semibold))
            Text(state.isTargeted ? "松手，暂放到 Perch" : "暂放到 Perch")
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(state.isTargeted ? Color.white : Color.primary)
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background {
            if state.isTargeted {
                Capsule().fill(Color.accentColor)
            } else {
                Capsule().fill(.regularMaterial)
            }
        }
        .overlay {
            Capsule().strokeBorder(Color.white.opacity(state.isTargeted ? 0.45 : 0), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        .scaleEffect(state.isTargeted ? 1.04 : 1)
    }
}
