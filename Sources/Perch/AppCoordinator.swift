import AppKit
import Observation
import SwiftUI

/// 应用协调器：装配各服务，处理激活。
@Observable @MainActor
final class AppCoordinator: NSObject, NSWindowDelegate {
    let settings = AppSettings()
    let store = ShelfStore()

    @ObservationIgnored private lazy var observation = DragObservationService(settings: settings)
    @ObservationIgnored private lazy var hotKey = GlobalHotKeyService()
    @ObservationIgnored private lazy var shelf = ShelfWindowController(store: store, settings: settings)
    @ObservationIgnored private lazy var topZone = TopDropZone(store: store)
    @ObservationIgnored private var settingsWindow: NSWindow?
    @ObservationIgnored private var statusItem: NSStatusItem?

    @ObservationIgnored private var pendingDragHide: Task<Void, Never>?
    @ObservationIgnored private var pendingDragOutCheck: Task<Void, Never>?

    /// 供设置页读取的辅助功能权限状态。
    var hasAccessibilityTrust: Bool { observation.hasAccessibilityTrust }

    /// 登录时启动：直接读写系统登录项（SMAppService），不落自存 Bool。
    var launchAtLoginEnabled: Bool {
        get { LoginItem.isEnabled }
        set { LoginItem.set(newValue) }
    }

    func start() {
        perchLog("start() begin")
        settings.onChange = { [weak self] in self?.applySettings() }
        hotKey.onPress = { [weak self] in self?.showShelf() }
        observation.onActivation = { [weak self] reason, point in self?.activate(reason, point: point) }
        observation.onDragActivityChanged = { [weak self] active in self?.dragActivityChanged(active) }
        // 顶部投放区：悬停在顶部 → 在顶部展开暂存区；直接在顶部松手 → 已入库，只需把暂存区开出来。
        topZone.onHover = { [weak self] point in self?.activate(.topZone, point: point) }
        topZone.onReceive = { [weak self] point in
            guard let self else { return }
            self.topZone.setHintVisible(false)
            self.shelf.clearAutoPresentation()
            self.shelf.show(near: point, focus: true, topAnchored: true)
        }
        shelf.onHide = { [weak self] in
            // 拖拽还在进行时关了暂存区，把顶部投放提示还回去。
            guard let self, self.topZone.isActive else { return }
            self.topZone.setHintVisible(true)
        }
        store.onDragOutCompleted = { [weak self] operation in self?.handleDragOut(operation) }
        observation.start()
        applySettings()
        perchLog("start() done, hasAccessibilityTrust=\(observation.hasAccessibilityTrust)")
        // 首次启动若未授权辅助功能，主动触发一次授权弹窗。
        // ad-hoc 签名下重编译会令 TCC 授权失效，这里仅弹一次提示，避免每次启动反复弹。
        if !observation.hasAccessibilityTrust {
            DispatchQueue.main.async { [weak self] in
                self?.observation.requestAccessibilityTrust()
            }
        }
    }

    func stop() {
        observation.stop()
        hotKey.unregister()
        shelf.stop()
        if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }
    }

    @objc func showShelf() {
        perchLog("showShelf() called")
        activate(.manual, point: NSEvent.mouseLocation)
    }

    /// 拖出结束后的收尾策略：
    /// - 用户显式打开「拖出后关闭」→ 只要落到目标就关；
    /// - 否则：条目已被移出（默认的交付即移出策略），一旦变空就自动关
    ///   （空则自动隐藏默认开启）；
    /// - 关掉移出策略时退回旧口径：移动成功才移出，复制保留，保留时不关。
    private func handleDragOut(_ operation: NSDragOperation) {
        guard !operation.isEmpty else { return }
        if settings.closeAfterDragOut {
            shelf.hide()
            return
        }
        // 条目在拖出回调里已按策略移出，落点完成后再判空。
        pendingDragOutCheck?.cancel()
        pendingDragOutCheck = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled, let self else { return }
            guard self.store.isEmpty, self.shelf.isShown else { return }
            // 这次拖出如果什么都没改动（拖回源目录），会挂一条提示。先让人读完再收，
            // 否则架子一闪就消失，看起来像文件被弄丢了。
            if self.store.notice != nil {
                let deadline = Date().addingTimeInterval(3.4)
                while !Task.isCancelled, self.store.notice != nil, Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(120))
                }
            }
            guard !Task.isCancelled, self.store.isEmpty, self.shelf.isShown else { return }
            perchLog("close after drag-out (shelf emptied by move)")
            self.shelf.hide()
        }
    }

    private func activate(_ reason: ActivationReason, point: CGPoint) {
        perchLog("activate(reason=\(reason), point=\(point))")
        // 任意屏幕都可以呈现（含外接屏）；窗口随后由 ShelfWindowController 定位到光标所在屏。
        // 用「最近屏幕」而不是严格命中：光标落在两屏之间的缝里时也要能唤出。
        guard ScreenGeometry.screen(for: point) != nil else { return }
        // 任何呼出都先撤掉顶部提示条（投放能力保留）：否则「拖拽中按快捷键」会看到
        // 顶部提示和暂存区同时出现——本轮问题 1。
        topZone.setHintVisible(false)
        // 拖拽触发的「空暂存区」是临时目标：没放东西就点别处 / 松手 → 自动收起。
        let automatic = reason == .topZone || reason == .shake || reason == .modifier
        shelf.show(near: point,
                   focus: !automatic,
                   automatic: automatic,
                   topAnchored: reason == .topZone)
    }

    /// 拖拽会话起止：开始拖东西时在每块屏幕顶部铺一个投放区（顶部投放目标），
    /// 松手后收起；0.6s 后再让「自动弹出的空暂存区」自行消失。
    private func dragActivityChanged(_ active: Bool) {
        pendingDragHide?.cancel()
        if active {
            guard settings.topZoneEnabled else { return }
            guard !settings.excludes(NSWorkspace.shared.frontmostApplication?.bundleIdentifier) else { return }
            topZone.show(on: NSScreen.screens)
        } else {
            topZone.hide()
            pendingDragHide = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self else { return }
                self.shelf.dismissIfAutoEmpty()
            }
        }
    }

    private func applySettings() {
        // 关掉「拖到顶部投放」时，正在显示的投放区也要立刻撤掉。
        if !settings.topZoneEnabled { topZone.hide() }
        // 唯一快捷键：呼出暂存区（默认 ⌃⌥空格，设置页可自定义）。
        if settings.hotKeyEnabled {
            _ = hotKey.register(keyCode: settings.shortcut.keyCode,
                                modifiers: settings.shortcut.modifiers)
        } else {
            hotKey.unregister()
        }
        installMenuBar()
    }

    private func installMenuBar() {
        guard settings.menuBarEnabled else {
            if let statusItem { NSStatusBar.system.removeStatusItem(statusItem); self.statusItem = nil }
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.image = Self.menuBarIcon()
            // 黑白 template 图标：仅用简单线条抽象出「托盘 + 纸张」，
            // 与应用图标同构但去掉彩色背景，一眼可辨为 Perch。
            item.button?.image?.isTemplate = true
            item.button?.imageScaling = .scaleProportionallyDown
            statusItem = item
        }
        let menu = NSMenu()
        let show = NSMenuItem(title: "显示暂存区", action: #selector(showShelf), keyEquivalent: "")
        show.target = self
        menu.addItem(show)

        // 文件操作只在暂存区右键里出现（同一份菜单），菜单栏不再挂「暂存区文件」子菜单：
        // 菜单栏拿不到「当前选中」，那份列表永远是整堆文件的旧语义，反而是个多余入口。
        menu.addItem(.separator())
        let prefs = NSMenuItem(title: "设置…", action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出 Perch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusItem?.menu = menu
    }

    private static func menuBarIcon() -> NSImage {
        // 18x18 黑白 template 图标（isTemplate = true，跟随菜单栏明暗自动着色）。
        // 抽象自应用图标核心元素，去掉背景色，仅黑线/黑块表达，一眼可辨为 Perch：
        //   托盘 = 圆角矮容器，左右上沿有「耳朵」，前缘中央有半圆指槽；
        //   纸张 = 两张斜插纸，前纸偏右遮后纸，前纸左下角向上翻卷的折角。
        // 坐标系为标准的非 flipped（原点左下、y 向上）：y 大在上（纸张），y 小在下（托盘）。
        let stroke: CGFloat = 1.4
        return NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            // 1. 托盘：圆角 U 形矮容器描边，两侧上沿微翘，底部圆润。
            let tray = NSBezierPath()
            tray.lineWidth = stroke
            tray.lineCapStyle = .round
            tray.lineJoinStyle = .round
            tray.move(to: NSPoint(x: 2.2, y: 7.2))
            tray.line(to: NSPoint(x: 2.2, y: 4.2))
            tray.curve(to: NSPoint(x: 5.2, y: 2.4), controlPoint1: NSPoint(x: 2.2, y: 3.0), controlPoint2: NSPoint(x: 3.4, y: 2.4))
            tray.line(to: NSPoint(x: 12.8, y: 2.4))
            tray.curve(to: NSPoint(x: 15.8, y: 4.2), controlPoint1: NSPoint(x: 14.6, y: 2.4), controlPoint2: NSPoint(x: 15.8, y: 3.0))
            tray.line(to: NSPoint(x: 15.8, y: 7.2))
            tray.stroke()

            // 2. 后层纸张（左后方，斜插，描边轮廓；明显偏左上方，与前纸拉开层次）。
            let back = NSBezierPath()
            back.lineWidth = stroke
            back.lineJoinStyle = .round
            back.move(to: NSPoint(x: 3.2, y: 8.4))
            back.line(to: NSPoint(x: 3.8, y: 15.0))
            back.line(to: NSPoint(x: 10.0, y: 15.0))
            back.line(to: NSPoint(x: 9.4, y: 8.4))
            back.close()
            back.stroke()

            // 3. 前层纸张（右前方，实心，左下角向上翻卷折角；缺口明显，与后纸/托盘保持间隙）。
            let front = NSBezierPath()
            front.lineJoinStyle = .round
            front.move(to: NSPoint(x: 6.8, y: 5.4))
            front.line(to: NSPoint(x: 6.8, y: 14.2))
            front.line(to: NSPoint(x: 14.6, y: 14.2))
            front.line(to: NSPoint(x: 14.6, y: 5.4))
            front.line(to: NSPoint(x: 11.0, y: 5.4))
            front.line(to: NSPoint(x: 6.8, y: 9.6))
            front.close()
            front.fill()

            return true
        }
    }

    // MARK: - 设置窗口

    @objc func openSettings() {
        if settingsWindow == nil {
            // 高度固定 = 内容 455 + 四周留白 60（内容 620×455 ↔ 窗口 680×515）。
            // 四个标签页共用同一个内容高度，切页时窗口不再伸缩。
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 680, height: 515),
                                  styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "Perch 设置"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = NSHostingView(rootView: SettingsView(settings: settings, coordinator: self))
            window.center()
            settingsWindow = window
        }
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        if NSApp.activationPolicy() == .regular { NSApp.setActivationPolicy(.accessory) }
    }

    func refreshObservation() {
        // 仅重新读取 TCC 授权状态，不主动弹授权框（避免每次点击都弹）。
        observation.refreshPermission()
        if !observation.hasAccessibilityTrust {
            // 未授权时不立即弹框，而是打开系统设置让用户手动授权；
            // 弹框仅由 start() 的首次启动流程负责，避免反复打扰。
            openAccessibilitySettings()
        }
    }

    /// 打开系统设置的辅助功能面板（跳转到 Perch 所在页）。
    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
}
