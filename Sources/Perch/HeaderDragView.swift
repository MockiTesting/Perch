import AppKit
import QuartzCore

/// 顶部拖拽把手：一个持久化的原生 NSView，悬停时横向伸展，
/// 单击在「迷你胶囊」与「展开」之间切换，按住拖动移动窗口。
/// 交互：悬停伸展、单击切换胶囊、按住拖动移位。
@MainActor
final class HeaderDragView: NSView {
    var onClick: (() -> Void)?

    /// 隐藏横线本身（仍保留点击/拖动热区）。收起成胶囊且胶囊里已有内容时用，
    /// 否则那条横线会把图标/数字劈成两半。
    var gripHidden = false {
        didSet { updateGrip() }
    }

    private let grip = CALayer()
    private var hoverArea: NSTrackingArea?
    private var mouseDownEvent: NSEvent?
    private var isDraggingWindow = false
    private var exceededDragThreshold = false
    private var isHovered = false

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        grip.bounds = CGRect(x: 0, y: 0, width: 80, height: 4)
        grip.cornerRadius = 2
        layer?.addSublayer(grip)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        updateGrip()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var acceptsFirstResponder: Bool { onClick != nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        grip.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hoverArea == nil {
            let area = NSTrackingArea(rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            hoverArea = area
            addTrackingArea(area)
        }
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateGrip()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        if !isDraggingWindow { updateGrip() }
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownEvent = event
        exceededDragThreshold = false
    }

    override func mouseDragged(with event: NSEvent) {
        guard let initial = mouseDownEvent, !isDraggingWindow else { return }
        let distance = hypot(event.locationInWindow.x - initial.locationInWindow.x,
                             event.locationInWindow.y - initial.locationInWindow.y)
        guard distance >= 4 else { return }
        exceededDragThreshold = true
        guard let window else { return }
        isDraggingWindow = true
        updateGrip()
        // 窗口位置完全交给系统：`performDrag` 走系统的窗口拖动循环，
        // 这里不做任何边界判定（无边框窗口可以被拖出屏幕外）。
        window.performDrag(with: initial)
        if NSEvent.pressedMouseButtons & 1 == 0 { stopTrackingDrag() }
    }

    override func mouseUp(with event: NSEvent) {
        let shouldClick = mouseDownEvent != nil && !exceededDragThreshold &&
            bounds.contains(convert(event.locationInWindow, from: nil))
        stopTrackingDrag()
        guard shouldClick else { return }
        onClick?()
    }

    private func stopTrackingDrag() {
        mouseDownEvent = nil
        exceededDragThreshold = false
        guard isDraggingWindow else { return }
        isDraggingWindow = false
        updateGrip()
    }

    private func updateGrip() {
        let expanded = isHovered || isDraggingWindow
        let width: CGFloat = expanded ? 80 : 80 * 0.32
        let baseOpacity: Float = isDraggingWindow ? 1 : (expanded ? 0.9 : 0.72)
        // hidden 时平时完全不显，悬停才留一道淡影（仍可点、可拖）。
        let opacity: Float = gripHidden ? (isHovered ? 0.5 : 0) : baseOpacity

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        grip.backgroundColor = NSColor(white: isDark ? 0.9 : 0.22, alpha: 1).cgColor
        grip.bounds.size.width = width
        grip.opacity = opacity
        grip.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }
}
