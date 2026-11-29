import AppKit
import Carbon

/// 全局快捷键注册（Carbon RegisterEventHotKey，无需辅助功能权限）。
/// 单一快捷键：呼出暂存区（暂存区有内容则唤出，为空则唤起空暂存区）。
@MainActor
final class GlobalHotKeyService {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    var onPress: (() -> Void)?

    /// 注册快捷键，返回状态码（0 = 成功）。
    @discardableResult
    func register(keyCode: UInt32, modifiers: UInt32) -> OSStatus {
        unregister()

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                guard let userData else { return noErr }
                let service = Unmanaged<GlobalHotKeyService>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in service.onPress?() }
                return noErr
            },
            1, &eventType, selfPtr, &handlerRef)

        guard status == noErr else { return status }

        let hotKeyID = EventHotKeyID(signature: OSType(0x50455243), id: 1) // "PERC"
        return RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
        if let handlerRef {
            RemoveEventHandler(handlerRef)
            self.handlerRef = nil
        }
    }
}
