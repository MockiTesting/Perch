import AppKit
import SwiftUI
import QuartzCore

/// 非激活浮窗面板：可成为 key window 但不抢前台，避免打断用户正在进行的拖放。
final class ShelfPanel: NSPanel {
    var onHide: (() -> Void)?
    var onEscape: (() -> Void)?
    var onDeleteSelection: (() -> Void)?
    var onSelectAll: (() -> Void)?
    var onQuickLook: (() -> Void)?
    var onCopySelection: (() -> Void)?
    var services: ShelfServicesController?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func close() { onHide?() }
    override func performClose(_ sender: Any?) { close() }
    override func cancelOperation(_ sender: Any?) { onEscape?() }

    /// 键盘操作：⌘A 全选、⌘C 复制、⌘W 关闭、空格快速查看、Delete 移除选中、Esc 返回/关闭。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            if event.modifierFlags.contains(.command) {
                switch event.charactersIgnoringModifiers?.lowercased() {
                case "a": onSelectAll?(); return true
                case "c": onCopySelection?(); return true
                case "w": onHide?(); return true
                default: break
                }
            }
            if event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
                switch event.keyCode {
                case 51, 117: onDeleteSelection?(); return true   // Delete / Forward Delete
                case 49: onQuickLook?(); return true              // Space
                case 53: onEscape?(); return true                 // Esc
                default: break
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// 透明窗口表面：绘制显式圆角阴影，独立于 key 状态。
/// 用自定义阴影替代系统 hasShadow，避免深色模式下出现黑色矩形轮廓。
final class ShelfSurfaceView: NSView {
    var cornerRadius: CGFloat = ShelfLayout.cornerRadius { didSet { needsLayout = true } }
    var onAppearanceChange: (() -> Void)?
    override var isOpaque: Bool { false }
    /// 非激活面板上的第一下点击也要落到视图里，否则要点两次才生效。
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        focusRingType = .none
        layer?.backgroundColor = NSColor.clear.cgColor
        applyElevation()
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearanceChange?()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyElevation()
        layer?.shadowPath = CGPath(roundedRect: bounds.insetBy(dx: ShelfLayout.shadowInset, dy: ShelfLayout.shadowInset),
                                  cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        CATransaction.commit()
    }

    private func applyElevation() {
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.18
        layer?.shadowRadius = 6
        layer?.shadowOffset = .zero
    }
}

/// 毛玻璃底板结构。
///
/// 关键差别在层级：容器层自己负责 `cornerRadius` / `cornerCurve` / `masksToBounds` / 1px 描边，
/// 真正的 `NSVisualEffectView` 只是它的子视图。之前 Perch 把材质直接当底板、上面再压一层
/// alpha 0.86~0.94 的色罩，结果材质被压成一块死灰的实色——毛玻璃感全无。
/// 现在不再叠任何色罩，让 `.behindWindow` 原样透出背后的模糊。
final class ShelfGlassView: NSView {
    private let effect = NSVisualEffectView()
    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1

        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.autoresizingMask = [.width, .height]
        effect.frame = bounds
        addSubview(effect)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        effect.frame = bounds
        CATransaction.commit()
    }

    func setCornerRadius(_ radius: CGFloat) {
        layer?.cornerRadius = radius
    }

    /// 自适应描边：深色用白色半透明、浅色用黑色半透明，把玻璃从相近背景里分离出来。
    func updateBorder() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        layer?.borderColor = NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.28 : 0.18).cgColor
    }
}

@MainActor
final class ShelfWindowController: NSWindowController {
    private let store: ShelfStore
    private let settings: AppSettings
    let panel: ShelfPanel
    let services: ShelfServicesController
    let dragHandle = HeaderDragView()

    private var surface: ShelfSurfaceView!
    private var glass: ShelfGlassView!
    private var hostingView: NSHostingView<ShelfView>!
    private var capsuleHost: NSHostingView<ShelfCapsuleView>!
    private var dropView: DropDestinationView!

    var onHide: (() -> Void)?

    // 胶囊收起状态
    private(set) var isCollapsed = false

    /// 「拖拽中自动弹出、且当时是空的」——这类展示在拖拽结束/点击别处后应自动收起。
    private var autoPresentation = false
    private var outsideClickMonitor: Any?

    var isShown: Bool { panel.isVisible }

    init(store: ShelfStore, settings: AppSettings) {
        self.store = store
        self.settings = settings
        self.services = ShelfServicesController(store: store)

        let size = ShelfLayout.stackSize
        let fullSize = CGSize(width: size.width + ShelfLayout.shadowInset * 2,
                              height: size.height + ShelfLayout.shadowInset * 2)
        let panel = ShelfPanel(
            contentRect: CGRect(origin: .zero, size: fullSize),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // 关键：关闭系统阴影，改由 ShelfSurfaceView 绘制圆角阴影（修复深色黑线）。
        panel.hasShadow = false
        panel.isMovableByWindowBackground = false
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .utilityWindow
        self.panel = panel

        super.init(window: panel)
        // 屏幕接法会变（拔线、合盖、插屏、改主显示器、拖动排列）。窗口不跟着处理，
        // 就会留在已经不存在的坐标上：暂存区看不见却还开着。
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenLayoutChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
        panel.onHide = { [weak self] in self?.hide() }
        panel.onEscape = { [weak self] in
            guard let self else { return }
            // 放大态先退回堆叠（等同「返回」），堆叠态才关闭。
            if self.store.presentation.isExpanded { self.store.goBack() } else { self.hide() }
        }
        panel.onDeleteSelection = { [weak self] in self?.store.removeSelection() }
        panel.onSelectAll = { [weak self] in self?.store.selectAll() }
        panel.onQuickLook = { [weak self] in
            guard let self else { return }
            self.services.presentQuickLook(self.store.exportURLs)
        }
        panel.onCopySelection = { [weak self] in
            guard let self else { return }
            self.services.copyToPasteboard(self.store.exportURLs)
        }
        panel.services = services
        setupContent()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func setupContent() {
        dropView = DropDestinationView(store: store)
        dropView.onReceive = { [weak self] in
            self?.clearAutoPresentation()
            self?.presentationChanged()
        }
        dropView.menuProvider = { [weak self] in self?.services.contextMenu() }

        surface = ShelfSurfaceView(frame: panel.contentView!.bounds)
        panel.contentView = surface
        surface.onAppearanceChange = { [weak self] in self?.updateGlassAppearance() }
        // 玻璃底板：作为 surface 的子视图（内缩 shadowInset），与 dropView 平级。
        // 层级：surface → [glass, dropView]，dropView 不能嵌在 glass 里，
        // 否则 NSVisualEffectView 的材质会被内部内容干扰，导致底板透明。
        glass = ShelfGlassView()
        glass.setCornerRadius(ShelfLayout.cornerRadius)

        let root = ShelfView(
            store: store,
            settings: settings,
            onClose: { [weak self] in self?.hide() },
            onBack: { [weak self] in self?.store.goBack() },
            onPresent: { [weak self] mode in self?.store.present(mode) }
        )
        hostingView = NSHostingView(rootView: root)
        hostingView.sizingOptions = []

        // 注意：surface 是 contentView，必须保持 translatesAutoresizingMaskIntoConstraints = true
        //（由窗口管理其 frame），否则 contentView 不会自动填充窗口导致内容不可见。
        glass.translatesAutoresizingMaskIntoConstraints = false
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        dropView.translatesAutoresizingMaskIntoConstraints = false

        // dropView 作为圆角裁切容器（拖放目标），内缩 shadowInset，与 glass 平级。
        dropView.wantsLayer = true
        dropView.layer?.cornerRadius = ShelfLayout.cornerRadius
        dropView.layer?.cornerCurve = .continuous
        dropView.layer?.masksToBounds = true
        dropView.layer?.backgroundColor = NSColor.clear.cgColor

        surface.addSubview(glass)
        surface.addSubview(dropView)
        dropView.addSubview(hostingView)

        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: ShelfLayout.shadowInset),
            glass.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -ShelfLayout.shadowInset),
            glass.topAnchor.constraint(equalTo: surface.topAnchor, constant: ShelfLayout.shadowInset),
            glass.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -ShelfLayout.shadowInset),
            dropView.leadingAnchor.constraint(equalTo: surface.leadingAnchor, constant: ShelfLayout.shadowInset),
            dropView.trailingAnchor.constraint(equalTo: surface.trailingAnchor, constant: -ShelfLayout.shadowInset),
            dropView.topAnchor.constraint(equalTo: surface.topAnchor, constant: ShelfLayout.shadowInset),
            dropView.bottomAnchor.constraint(equalTo: surface.bottomAnchor, constant: -ShelfLayout.shadowInset),
            hostingView.leadingAnchor.constraint(equalTo: dropView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: dropView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: dropView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: dropView.bottomAnchor),
        ])

        // 胶囊视图（收起态）
        capsuleHost = NSHostingView(rootView: ShelfCapsuleView(store: store))
        capsuleHost.sizingOptions = []
        capsuleHost.translatesAutoresizingMaskIntoConstraints = false
        capsuleHost.isHidden = true
        dropView.addSubview(capsuleHost, positioned: .above, relativeTo: hostingView)
        NSLayoutConstraint.activate([
            capsuleHost.centerXAnchor.constraint(equalTo: dropView.centerXAnchor),
            capsuleHost.topAnchor.constraint(equalTo: dropView.topAnchor),
            capsuleHost.widthAnchor.constraint(equalToConstant: ShelfLayout.capsuleSize.width),
            capsuleHost.heightAnchor.constraint(equalToConstant: ShelfLayout.capsuleSize.height),
        ])

        // 拖拽把手：叠在内容上方，点击切换胶囊、拖动移动窗口。
        dragHandle.translatesAutoresizingMaskIntoConstraints = false
        dropView.addSubview(dragHandle, positioned: .above, relativeTo: capsuleHost)
        NSLayoutConstraint.activate([
            dragHandle.centerXAnchor.constraint(equalTo: dropView.centerXAnchor),
            dragHandle.topAnchor.constraint(equalTo: dropView.topAnchor, constant: ShelfLayout.handleTopInset),
            dragHandle.widthAnchor.constraint(equalToConstant: ShelfLayout.handleSize.width),
            dragHandle.heightAnchor.constraint(equalToConstant: ShelfLayout.handleSize.height),
        ])
        dragHandle.onClick = { [weak self] in
            guard let self else { return }
            if self.isCollapsed { self.restore() } else { self.collapse() }
        }

        updateGlassAppearance()

        // 展示形态变化（含「清空后自动收回堆叠」）统一由 store 回调驱动窗口尺寸。
        store.onPresentationChange = { [weak self] in self?.presentationChanged() }
    }

    private func presentationChanged() {
        guard !isCollapsed else { return }
        let size = store.presentation.isExpanded ? ShelfLayout.expandedSize : ShelfLayout.stackSize
        let fullSize = CGSize(width: size.width + ShelfLayout.shadowInset * 2,
                              height: size.height + ShelfLayout.shadowInset * 2)
        let center = CGPoint(x: panel.frame.midX, y: panel.frame.midY)
        panel.setFrame(clampedFrame(centered: center, size: fullSize), display: true, animate: true)
    }

    // MARK: - 胶囊收起 / 展开

    func collapse() {
        guard panel.isVisible, !isCollapsed,
              !store.isDraggingOut, !store.isDropTargeted else { return }
        isCollapsed = true

        // 缩到胶囊大小，保持中心不变。
        let capsuleFull = CGSize(width: ShelfLayout.capsuleSize.width + ShelfLayout.shadowInset * 2,
                                 height: ShelfLayout.capsuleSize.height + ShelfLayout.shadowInset * 2)
        let target = CGRect(x: panel.frame.midX - capsuleFull.width / 2,
                            y: panel.frame.midY - capsuleFull.height / 2,
                            width: capsuleFull.width, height: capsuleFull.height)

        hostingView.isHidden = true
        capsuleHost.isHidden = false
        // 胶囊里已经有数量等信息时，藏掉那条横线，避免图标/数字被横线劈成两半。
        // 空胶囊时才保留横线作为唯一的操作提示。
        dragHandle.gripHidden = !store.isEmpty
        updateCornerRadius(collapsed: true)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(target, display: true)
        }
        panel.resignKey()
    }

    /// - Parameter frame: 还原后的目标 frame。`show` 会把按光标算好的位置传进来：
    ///   **动画一旦启动就会覆盖随后的同步定位**（实测最终停在动画目标上），
    ///   所以必须先算好位置、再启动还原动画，顺序反了窗口就留在胶囊原位。
    func restore(to frame: CGRect? = nil) {
        guard isCollapsed, !store.isDraggingOut, !store.isDropTargeted else { return }
        isCollapsed = false

        // 尺寸按「当前展示形态」重算：收起期间若被清空（形态已回落到堆叠），
        // 不能再用收起前记下的放大尺寸还原。
        let size = store.presentation.isExpanded ? ShelfLayout.expandedSize : ShelfLayout.stackSize
        let fullSize = CGSize(width: size.width + ShelfLayout.shadowInset * 2,
                             height: size.height + ShelfLayout.shadowInset * 2)
        let target = frame ?? clampedFrame(centered: CGPoint(x: panel.frame.midX, y: panel.frame.midY), size: fullSize)

        capsuleHost.isHidden = true
        hostingView.isHidden = false
        dragHandle.gripHidden = false
        updateCornerRadius(collapsed: false)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            panel.animator().setFrame(target, display: true)
        } completionHandler: { [weak self] in
            guard let self, self.panel.isVisible else { return }
            self.panel.makeKey()
        }
    }

    /// 以给定中心生成窗口 frame，并夹在屏幕可见范围内。
    private func clampedFrame(centered center: CGPoint, size: CGSize) -> CGRect {
        let frame = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2,
                           width: size.width, height: size.height)
        guard let screen = ScreenGeometry.screen(for: center)
                ?? panel.screen ?? ScreenGeometry.fallbackScreen else { return frame }
        return clamped(frame, into: screen)
    }

    private func updateCornerRadius(collapsed: Bool) {
        let radius = collapsed ? ShelfLayout.capsuleCornerRadius : ShelfLayout.cornerRadius
        surface.cornerRadius = radius
        glass.setCornerRadius(radius)
        dropView.layer?.cornerRadius = radius
        dropView.layer?.masksToBounds = true
    }

    /// 描边跟随外观（深色白 0.28 / 浅色黑 0.18，1px）。
    /// 不再有任何色罩——材质保持 `.hudWindow` + `.behindWindow` 的原样透感。
    private func updateGlassAppearance() {
        glass.updateBorder()
    }

    // MARK: - 呈现

    /// - Parameter topAnchored: 从屏幕顶部往下展开（顶部投放用）。否则开在光标上方，
    ///   此时光标在面板外 12pt，原地松手会落空。
    func show(near point: CGPoint, focus: Bool = false, automatic: Bool = false, topAnchored: Bool = false) {
        perchLog("show(near: \(point), focus: \(focus), automatic: \(automatic), topAnchored: \(topAnchored), isVisible: \(panel.isVisible), frame: \(panel.frame))")
        // 自动弹出的空暂存区才允许「点别处自动收起」，已有文件不动它。
        if automatic, !panel.isVisible || isCollapsed, store.isEmpty {
            autoPresentation = true
            startOutsideClickMonitor()
        }
        if isCollapsed {
            // 收起态：先按光标算好还原后的位置，再让还原动画直接朝它走。
            let size = store.presentation.isExpanded ? ShelfLayout.expandedSize : ShelfLayout.stackSize
            let fullSize = CGSize(width: size.width + ShelfLayout.shadowInset * 2,
                                  height: size.height + ShelfLayout.shadowInset * 2)
            restore(to: frame(near: point, size: fullSize, topAnchored: topAnchored))
            // 还原被拖放状态挡住时（isCollapsed 仍为 true），至少把胶囊挪到光标处。
            if isCollapsed { position(near: point, topAnchored: topAnchored) }
        } else {
            if !panel.isVisible {
                panel.alphaValue = 0
                panel.orderFrontRegardless()
            }
            position(near: point, topAnchored: topAnchored)
        }
        if focus { panel.makeKey() }
        perchLog("show -> positioned at \(panel.frame), visible=\(panel.isVisible), alpha=\(panel.alphaValue)")
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        stopOutsideClickMonitor()
        autoPresentation = false
        panel.orderOut(nil)
        isCollapsed = false
        hostingView.isHidden = false
        capsuleHost.isHidden = true
        dragHandle.gripHidden = false
        updateCornerRadius(collapsed: false)
        onHide?()
    }

    // MARK: - 自动收起（拖拽唤起、没放东西、点击别处 → 关闭）

    /// 点面板以外的位置时收起。只对「自动弹出的空暂存区」生效，已暂存文件的不受影响。
    func dismissIfAutoEmpty() {
        guard autoPresentation, store.isEmpty, !store.isDropTargeted, !isCollapsed else { return }
        perchLog("auto-dismiss (empty shelf, no drop)")
        hide()
    }

    /// 收到内容后解除「临时目标」状态：已经有文件了，就不该再因为点别处而消失。
    func clearAutoPresentation() {
        autoPresentation = false
        stopOutsideClickMonitor()
    }

    private func startOutsideClickMonitor() {
        guard outsideClickMonitor == nil else { return }
        // 全局监听只会收到「别的 App」的点击，点面板自身不会触发。
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismissIfAutoEmpty() }
        }
    }

    private func stopOutsideClickMonitor() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    /// 按光标算窗口 frame：取光标实际所在的屏幕（缝隙取最近屏），夹在可见区内。
    private func frame(near point: CGPoint, size: CGSize, topAnchored: Bool) -> CGRect? {
        guard let screen = ScreenGeometry.screen(for: point) ?? ScreenGeometry.fallbackScreen else { return nil }
        let vf = screen.visibleFrame
        var x = point.x - size.width / 2
        // 顶部投放：上沿紧贴菜单栏下缘往下展开，光标因此落在面板里（松手接得住）。
        var y = topAnchored ? vf.maxY - size.height - 4 : point.y - size.height - 12
        x = min(max(x, vf.minX + 8), vf.maxX - size.width - 8)
        y = min(max(y, vf.minY + 8), max(vf.minY + 8, vf.maxY - size.height - 8))
        return CGRect(x: x, y: y, width: size.width, height: size.height)
    }

    private func position(near point: CGPoint, topAnchored: Bool) {
        guard let frame = frame(near: point, size: panel.frame.size, topAnchored: topAnchored) else { return }
        panel.setFrameOrigin(frame.origin)
    }

    // MARK: - 窗口边界

    // 拖动时不做边界约束：无边框窗口不受 `constrainFrameRect(_:to:)` 限制，
    // 允许被拖出屏幕外；这里不额外拦截，也不做贴边回弹。

    /// 屏幕接法变了：把窗口重新绑回它现在所在（或最近）的那块屏。
    ///
    /// 所有坐标都从 `NSScreen.screens` 现取，不记住任何「第几块屏」的假设——
    /// 内屏可能合盖消失、外接屏可能被设成主显示器、两块屏的左右顺序也可能整反
    /// （坐标正负号随之变）。窗口留在已不存在的坐标上就再也看不见了。
    @objc private func screenLayoutChanged() {
        guard panel.isVisible,
              let screen = ScreenGeometry.screen(for: CGPoint(x: panel.frame.midX, y: panel.frame.midY))
                        ?? ScreenGeometry.fallbackScreen
        else { return }
        let frame = clamped(panel.frame, into: screen)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
    }

    /// 把窗口夹进这块屏的可见区，四周留 8pt 余量（与定位逻辑一致）。
    private func clamped(_ frame: CGRect, into screen: NSScreen) -> CGRect {
        var frame = frame
        let vf = screen.visibleFrame
        frame.origin.x = min(max(frame.origin.x, vf.minX + 8), max(vf.minX + 8, vf.maxX - frame.width - 8))
        frame.origin.y = min(max(frame.origin.y, vf.minY + 8), max(vf.minY + 8, vf.maxY - frame.height - 8))
        return frame
    }

    func stop() {
        panel.orderOut(nil)
    }
}

/// 拖放接收视图：注册为拖放目标。
final class DropDestinationView: NSView {
    private let store: ShelfStore
    var onReceive: (() -> Void)?
    /// 右键菜单：内容由选中决定（堆叠态 / 未选中时返回 nil，即不弹菜单）。
    /// AppKit 的右键会在命中视图没菜单时沿响应链上抛到这里。
    var menuProvider: (() -> NSMenu?)?

    init(store: ShelfStore) {
        self.store = store
        super.init(frame: .zero)
        registerForDraggedTypes([.fileURL, .init("public.file-url")])
        let promiseTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        registerForDraggedTypes(promiseTypes)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func menu(for event: NSEvent) -> NSMenu? {
        menuProvider?() ?? super.menu(for: event)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !store.isDraggingOut else { return [] }
        store.isDropTargeted = true
        return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !store.isDraggingOut else { return [] }
        store.isDropTargeted = true
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        store.isDropTargeted = false
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        store.isDropTargeted = false
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { store.isDropTargeted = false }
        let ok = store.receive(sender)
        if ok { onReceive?() }
        return ok
    }
}
