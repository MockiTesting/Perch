import Foundation
import ServiceManagement

/// 登录时启动。走 `SMAppService.mainApp`（macOS 13+）：app 自己注册成登录项，
/// 不需要 helper、不需要写 plist，卸载时由系统一并清掉。
/// 状态不落自己的 preferences，每次直接问系统。
enum LoginItem {
    /// 只有 `.enabled` 算开；`.requiresApproval` 是"还没放行"，对开关来说仍没生效。
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    /// 返回 nil 表示成功，否则是给用户看的错误描述。
    @discardableResult
    static func set(_ on: Bool) -> String? {
        let service = SMAppService.mainApp
        do {
            if on {
                guard service.status != .enabled else { return nil }
                try service.register()
            } else {
                guard service.status != .notRegistered else { return nil }
                try service.unregister()
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
