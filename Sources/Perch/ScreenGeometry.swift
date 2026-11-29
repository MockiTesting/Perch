import AppKit

/// 屏幕几何工具：刘海检测、屏幕解析、顶部投放区。
///
/// 这里所有判断都必须是**运行时**的。用户的接法会变：内屏可能合盖不在线、
/// 外接屏可能被设成主显示器、内屏可能排在外接屏左边或右边（坐标因此是负数或正数）。
/// 所以：
///  - 不缓存屏幕列表，每次向系统要快照（拔线、合盖、改主屏后缓存立刻过期）；
///  - 不假设「screens[0] 是内屏」或「内屏在左边」；
///  - 不假设原点 (0,0) 在内屏上——它永远在主显示器上，而主显示器可能是外接屏。
enum ScreenGeometry {
    /// 当前在线的所有屏幕。顺序由系统给，不能用来判断哪块是内屏。
    static var activeScreens: [NSScreen] { NSScreen.screens }

    /// 判断某块屏幕是否带刘海：顶部安全区内缩大于 0，或有 auxiliary top 区域。
    static func hasNotch(_ screen: NSScreen) -> Bool {
        if screen.safeAreaInsets.top > 0 { return true }
        if screen.auxiliaryTopLeftArea != nil || screen.auxiliaryTopRightArea != nil { return true }
        return false
    }

    /// 主显示器：原点 (0,0) 与菜单栏所在的那块。
    /// 它**可能是外接屏**（外接屏被设成「主显示器」时），因此不能把它当「内屏」用。
    static var menuBarScreen: NSScreen? {
        NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.screens.first
    }

    /// 严格判断点落在哪块屏幕内：落两屏之间的缝、或全屏之外时返回 nil。
    static func screen(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) }
    }

    /// 解析一个全局坐标点对应的屏幕，用于窗口定位。
    ///
    /// 先找包含该点的屏幕；落在两屏之间那条几像素的缝里（或刚好压在外沿）时，
    /// 取**矩形距离最近**的那块，而不是硬回退到某一块固定屏幕 —— 后者在
    /// 「内屏换到另一侧 / 只剩外接屏」时会把窗口扔到用户没看的那块屏上。
    static func screen(for point: CGPoint) -> NSScreen? {
        if let hit = screen(containing: point) { return hit }
        let screens = NSScreen.screens
        guard let index = nearestIndex(to: point, among: screens.map(\.frame)) else { return nil }
        return screens[index]
    }

    /// 纯几何：返回离 `point` 最近的屏幕矩形下标（按矩形距离，不是中心距离）。
    ///
    /// 抽成独立函数是为了能离线验证各种接法——内屏在左 / 在右 / 在下、只接外接屏、
    /// 外接屏当主屏——这些排布无法在同一台机器上同时复现。
    static func nearestIndex(to point: CGPoint, among frames: [CGRect]) -> Int? {
        guard !frames.isEmpty else { return nil }
        var best: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (index, frame) in frames.enumerated() {
            let dx = max(frame.minX - point.x, point.x - frame.maxX, 0)
            let dy = max(frame.minY - point.y, point.y - frame.maxY, 0)
            let distance = dx * dx + dy * dy
            if distance < bestDistance {
                bestDistance = distance
                best = index
            }
        }
        return best
    }

    /// 兜底屏幕：鼠标所在屏 → 主显示器 → 任意一块。
    /// 只在拿不到光标位置（启动早期、无鼠标事件）时才走到后两档。
    static var fallbackScreen: NSScreen? {
        screen(for: NSEvent.mouseLocation) ?? menuBarScreen ?? NSScreen.screens.first
    }

    /// 顶部投放区矩形：从屏幕最顶边（菜单栏/刘海）往下一段，宽 320。
    ///
    /// 旧实现是 `visibleFrame.maxY - 24 ..< visibleFrame.maxY` 的 24pt 窄带——
    /// 光标贴在菜单栏上时其实在带外，而且窗口开在光标下方 12pt，原地松手必然落空。
    /// 现在这个矩形同时是窗口尺寸与可投放范围：只要光标在顶部这一条里松手就能入库。
    ///
    /// 菜单栏高度按**这块屏自己**算：外接屏通常没有菜单栏（差值为 0），
    /// 有刘海的内屏差值就是刘海高度。上限 60pt 是防呆——某块屏把 Dock 放在顶部时
    /// 差值会包含 Dock，不能让投放区跟着变成一条大窗。
    static func topDropZoneRect(on screen: NSScreen) -> CGRect {
        let width = min(320, screen.frame.width - 40)
        let topStrip = min(60, max(24, screen.frame.maxY - screen.visibleFrame.maxY))
        let height = topStrip + 52
        return CGRect(x: screen.frame.midX - width / 2,
                      y: screen.frame.maxY - height,
                      width: width,
                      height: height)
    }
}
