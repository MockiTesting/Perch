import AppKit

/// 应用日志：仅在 Debug 构建输出，Release 构建完全剔除（避免 NSAttributed/落盘开销）。
func perchLog(_ message: @autoclosure () -> String) {
    #if DEBUG
    NSLog("[Perch] \(message())")
    #endif
}

/// 应用入口（top-level）。
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let c = AppCoordinator()
        coordinator = c
        c.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.stop()
    }

    /// 再次激活（点击 Dock 图标 / open -a Perch）时打开设置页。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        coordinator?.openSettings()
        return true
    }
}
