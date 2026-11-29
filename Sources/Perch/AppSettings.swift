import AppKit
import Observation
import Carbon

/// 摇晃灵敏度。
///
/// 三档只调两个量：**噪声门**（一次换向后至少要走多远才算数）与**换向积分阈值**
/// （需要累多少换向能量）。判定是时间驱动的，跟晃动快慢关系不大：
/// 慢慢大幅晃也能累到阈值，细碎抖动既过不了噪声门、也累不出分。
enum ShakeSensitivity: String, CaseIterable, Identifiable, Codable {
    case gentle, balanced, firm
    var id: Self { self }

    var title: String {
        switch self {
        case .gentle: "轻晃"
        case .balanced: "适中"
        case .firm: "用力"
        }
    }

    /// 噪声门（点）：一次换向后至少走出这么远才算一次有效换向。
    var noiseGate: CGFloat {
        switch self { case .gentle: 10; case .balanced: 13; case .firm: 16 }
    }

    /// 换向积分阈值。单笔权重上限 2.0（一个 80pt 的大来回），
    /// 因此三档大致对应「1.5 / 2 / 2.5 个 40pt 来回」。
    var threshold: CGFloat {
        switch self { case .gentle: 1.5; case .balanced: 1.9; case .firm: 2.5 }
    }
}

/// 拖拽中唤出的修饰键。
enum DragModifier: String, CaseIterable, Identifiable, Codable {
    case shift, option, control, command
    var id: Self { self }
    var title: String {
        switch self {
        case .shift: "⇧ Shift"
        case .option: "⌥ Option"
        case .control: "⌃ Control"
        case .command: "⌘ Command"
        }
    }
    var flag: NSEvent.ModifierFlags {
        switch self {
        case .shift: .shift
        case .option: .option
        case .control: .control
        case .command: .command
        }
    }
}

/// 从暂存区拖出时的语义：普通拖出 + 一个可配置的修饰键翻转语义。
struct MoveDragShortcut: Codable, Equatable {
    /// 默认语义：false = 复制，true = 移动。
    var defaultIsMove: Bool
    /// 按住该修饰键时翻转默认语义。
    var modifier: DragModifier

    static let standard = MoveDragShortcut(defaultIsMove: false, modifier: .shift)
}

/// 全局快捷键（Carbon 键码 + 修饰键掩码）。
struct HotKeyShortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    var keyLabel: String

    static let standard = Self(keyCode: 49, modifiers: UInt32(controlKey | optionKey), keyLabel: "空格")

    @MainActor var label: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map(\.1).joined()
            + (keyCode == 49 ? "空格" : keyLabel)
    }

    static func carbonFlags(_ flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.control) { result |= UInt32(controlKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        return result
    }
}

/// 应用设置，Observable 以便 SwiftUI 设置页直接绑定。
@Observable @MainActor
final class AppSettings {
    // 触发方式开关
    var shakeEnabled: Bool { didSet { save() } }
    var modifierEnabled: Bool { didSet { save() } }
    var topZoneEnabled: Bool { didSet { save() } }   // 刘海 / 屏幕顶部中央，运行时自动二选一
    var hotKeyEnabled: Bool { didSet { save() } }
    var menuBarEnabled: Bool { didSet { save() } }

    // 触发参数
    var sensitivity: ShakeSensitivity { didSet { save() } }
    var modifier: DragModifier { didSet { save() } }
    var moveShortcut: MoveDragShortcut { didSet { save() } }

    // 快捷键
    var shortcut: HotKeyShortcut { didSet { save() } }            // 呼出暂存区（单一快捷键，可自定义）

    // 排除应用（bundle ID 数组）
    var excludedBundleIDs: [String] { didSet { save() } }

    // 其他
    /// 拖出成功后关闭暂存区。
    /// 默认关闭：复制拖出后文件仍在，关掉反而像丢东西。
    var closeAfterDragOut: Bool { didSet { save() } }
    /// 拖出成功后把条目从暂存区移出（默认档）。
    /// 默认开启：只要落点接受了这次拖放（复制或移动都算），文件就已经交出去了，
    /// 暂存区不再留一份。关掉则退回旧口径 —— 复制保留、移动成功才移除。
    var removeAfterDragOut: Bool { didSet { save() } }

    @ObservationIgnored var onChange: (() -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    /// 初始化期间任何一次 `didSet` 触发的 `save()` 都会把「还没赋值的属性」写进 UserDefaults，
    /// 一旦写进去就成了显式值、盖掉 `register` 的默认值（新加的开关明明默认开，装完却是关的）。
    /// 所以加载完成前不允许落盘。
    @ObservationIgnored private var isLoaded = false

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            "shakeEnabled": true,
            "modifierEnabled": true,
            "topZoneEnabled": true,
            "hotKeyEnabled": true,
            "menuBarEnabled": true,
            "closeAfterDragOut": false,
            "removeAfterDragOut": true,
        ])
        shakeEnabled = defaults.bool(forKey: "shakeEnabled")
        modifierEnabled = defaults.bool(forKey: "modifierEnabled")
        topZoneEnabled = defaults.bool(forKey: "topZoneEnabled")
        hotKeyEnabled = defaults.bool(forKey: "hotKeyEnabled")
        menuBarEnabled = defaults.bool(forKey: "menuBarEnabled")
        sensitivity = ShakeSensitivity(rawValue: defaults.string(forKey: "sensitivity") ?? "") ?? .balanced
        modifier = DragModifier(rawValue: defaults.string(forKey: "modifier") ?? "") ?? .shift
        moveShortcut = defaults.data(forKey: "moveShortcut").flatMap {
            try? JSONDecoder().decode(MoveDragShortcut.self, from: $0)
        } ?? .standard
        shortcut = defaults.data(forKey: "shortcut").flatMap {
            try? JSONDecoder().decode(HotKeyShortcut.self, from: $0)
        } ?? .standard
        excludedBundleIDs = defaults.stringArray(forKey: "excludedBundleIDs") ?? []
        closeAfterDragOut = defaults.bool(forKey: "closeAfterDragOut")
        removeAfterDragOut = defaults.bool(forKey: "removeAfterDragOut")
        isLoaded = true
    }

    /// 添加排除应用（去重、忽略空值）。
    func addExcludedApp(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard !excludedBundleIDs.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
        excludedBundleIDs.append(trimmed)
    }

    /// 移除指定排除应用。
    func removeExcludedApps(_ bundleIDs: Set<String>) {
        excludedBundleIDs.removeAll { bundleIDs.contains($0) }
    }

    func excludes(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        return excludedBundleIDs.contains(bundleID)
    }

    private func save() {
        guard isLoaded else { return }
        defaults.set(shakeEnabled, forKey: "shakeEnabled")
        defaults.set(modifierEnabled, forKey: "modifierEnabled")
        defaults.set(topZoneEnabled, forKey: "topZoneEnabled")
        defaults.set(hotKeyEnabled, forKey: "hotKeyEnabled")
        defaults.set(menuBarEnabled, forKey: "menuBarEnabled")
        defaults.set(sensitivity.rawValue, forKey: "sensitivity")
        defaults.set(modifier.rawValue, forKey: "modifier")
        defaults.set(try? JSONEncoder().encode(moveShortcut), forKey: "moveShortcut")
        defaults.set(try? JSONEncoder().encode(shortcut), forKey: "shortcut")
        defaults.set(excludedBundleIDs, forKey: "excludedBundleIDs")
        defaults.set(closeAfterDragOut, forKey: "closeAfterDragOut")
        defaults.set(removeAfterDragOut, forKey: "removeAfterDragOut")
        onChange?()
    }
}
