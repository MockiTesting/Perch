import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 设置页。
struct SettingsView: View {
    @Bindable var settings: AppSettings
    let coordinator: AppCoordinator

    @State private var selectedTab: Tab = .triggers

    private enum Tab: Hashable { case triggers, dragOut, excluded, general }

    var body: some View {
        TabView(selection: $selectedTab) {
            triggersTab.tabItem { Label("触发", systemImage: "cursorarrow.motionlines") }.tag(Tab.triggers)
            dragOutTab.tabItem { Label("拖出", systemImage: "arrow.up.right") }.tag(Tab.dragOut)
            excludedTab.tabItem { Label("排除应用", systemImage: "hand.raised") }.tag(Tab.excluded)
            generalTab.tabItem { Label("通用", systemImage: "gearshape") }.tag(Tab.general)
        }
        .padding(20)
        .frame(width: 620, height: Self.contentHeight)
    }

    /// 四个标签页共用同一个高度，取内容最多的「触发」页所需的 455：
    /// 之前每页各取所需高度、切页时让窗口跟着伸缩，视觉上就是一次突兀的跳动。
    /// 现在窗口高度固定，切页只有内容替换，没有任何位移。
    private static let contentHeight: CGFloat = 455

    /// 一段说明文字：作为「上一项」的附注，紧贴在该项下方。
    private func annotation(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 「控件 + 附注」合成一个 Form 行：说明不会再被 Form 的行分隔线切开，
    /// 但 LabeledContent 保证了控件仍与其它行右对齐。
    @ViewBuilder
    private func annotated<Control: View>(_ note: String, @ViewBuilder control: () -> Control) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            control()
                .frame(maxWidth: .infinity, alignment: .leading)
            annotation(note)
        }
    }

    // MARK: - 触发方式

    private var triggersTab: some View {
        Form {
            Section("呼出方式") {
                Toggle("摇晃呼出", isOn: $settings.shakeEnabled)

                annotated("轻晃：小幅来回几次即可；适中：需明确的反复摆动；用力：需幅度明显的往复。") {
                    LabeledContent("灵敏度") {
                        Picker("", selection: $settings.sensitivity) {
                            ForEach(ShakeSensitivity.allCases, id: \.self) { s in
                                Text(s.title).tag(s)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    .disabled(!settings.shakeEnabled)
                }

                Toggle("按键呼出", isOn: $settings.modifierEnabled)

                LabeledContent("按键") {
                    Picker("", selection: $settings.modifier) {
                        ForEach(DragModifier.allCases, id: \.self) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                .disabled(!settings.modifierEnabled)

                annotated("拖拽文件到屏幕顶部中央：顶部出现投放条，悬停 0.1 秒就在顶部展开暂存区，直接松手也会收进暂存区。") {
                    Toggle(topZoneLabel, isOn: $settings.topZoneEnabled)
                }

                Toggle("全局快捷键呼出", isOn: $settings.hotKeyEnabled)

                annotated("点击键位后按下新组合键，Esc 取消；快捷键需包含至少一个修饰键。") {
                    HStack {
                        Text("呼出快捷键")
                        Spacer()
                        ShortcutRecorder(shortcut: settings.shortcut) {
                            settings.shortcut = $0
                        }
                        .frame(width: 160, height: 28)
                        .disabled(!settings.hotKeyEnabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// 投放区铺满当前所有屏幕，所以文案看的是「这次运行里有没有带刘海的屏」，
    /// 而不是预设的某一台：只接外接屏时根本没有刘海，说「刘海投放」会误导。
    private var topZoneLabel: String {
        ScreenGeometry.activeScreens.contains(where: ScreenGeometry.hasNotch)
            ? "拖到屏幕顶部（刘海处）投放"
            : "拖到屏幕顶部投放"
    }

    // MARK: - 拖出语义

    private var dragOutTab: some View {
        Form {
            Section("从暂存区拖出") {
                LabeledContent("默认拖出操作") {
                    Picker("", selection: Binding(
                        get: { settings.moveShortcut.defaultIsMove },
                        set: { settings.moveShortcut.defaultIsMove = $0 }
                    )) {
                        Text("复制").tag(false)
                        Text("移动").tag(true)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                LabeledContent("按住此键切换为另一操作") {
                    Picker("", selection: Binding(
                        get: { settings.moveShortcut.modifier },
                        set: { settings.moveShortcut.modifier = $0 }
                    )) {
                        ForEach(DragModifier.allCases, id: \.self) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                // 说明紧跟在两个选择项下方（用户要求：放在「从暂存区拖出」的下方），不再单开一节。
                annotation(shortcutExplanation)
                    .padding(.leading, 2)
            }

            Section("拖出之后") {
                annotated(removeAfterDragOutNote) {
                    Toggle("拖出后从暂存区移出", isOn: $settings.removeAfterDragOut)
                }
                annotated(closeAfterDragOutNote) {
                    Toggle("拖出后关闭暂存区", isOn: $settings.closeAfterDragOut)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var shortcutExplanation: String {
        let def = settings.moveShortcut.defaultIsMove ? "移动" : "复制"
        let alt = settings.moveShortcut.defaultIsMove ? "复制" : "移动"
        return "当前：普通拖出为\(def)；开始拖动之前先按住 \(settings.moveShortcut.modifier.title) 再拖出为\(alt)（已经拖起来之后再按无效）。"
    }

    /// 关闭策略按通行默认值：只有「移动拖出后架子变空」才自动关。
    private var closeAfterDragOutNote: String {
        if settings.closeAfterDragOut {
            return "只要文件成功拖到目标（复制或移动），暂存区立即关闭。"
        }
        if settings.removeAfterDragOut {
            return "默认不关闭。拖出后条目已移出，暂存区变空则自动关闭。"
        }
        return "默认不关闭。移动拖出会把文件从暂存区移除，移空后自动关闭；复制拖出后文件仍在，暂存区保持打开。"
    }

    /// 移出策略默认「落点接受即移出」。
    ///
    /// 关闭档只对「复制」有意义：移动拖出后原文件已经不在原位置，条目留着就成了指向
    /// 空文件的死条目，只能一并移出。写清楚这一点，免得开关名和实际行为看着矛盾。
    private var removeAfterDragOutNote: String {
        if settings.removeAfterDragOut {
            return "落点接受这次拖放后（复制、移动都算），条目立即从暂存区移出。"
        }
        return "复制拖出后条目留在暂存区；移动拖出且文件确实离开原位置时，条目随之一并移出（拖回原目录是空操作，条目保留并提示）。"
    }

    // MARK: - 排除应用

    private var excludedTab: some View {
        ExcludedAppsTab(settings: settings)
    }

    // MARK: - 通用

    private var generalTab: some View {
        Form {
            Section("通用") {
                Toggle("菜单栏图标", isOn: $settings.menuBarEnabled)
                Toggle("登录时自动启动", isOn: Binding(
                    get: { coordinator.launchAtLoginEnabled },
                    set: { coordinator.launchAtLoginEnabled = $0 }
                ))
            }

            Section("权限") {
                HStack {
                    Text("辅助功能访问")
                    Spacer()
                    Text(coordinator.hasAccessibilityTrust ? "已允许" : "未允许")
                        .foregroundStyle(coordinator.hasAccessibilityTrust ? .green : .red)
                    if !coordinator.hasAccessibilityTrust {
                        Button("打开系统设置") { coordinator.openAccessibilitySettings() }
                    }
                    Button("重新检查") { coordinator.refreshObservation() }
                }
            }

            Section("关于") {
                LabeledContent("应用", value: "Perch — 文件暂存架")
                LabeledContent("版本", value: versionString)
            }
        }
        .formStyle(.grouped)
    }

    private var versionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0.1.1"
        let build = info?["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? version : "\(version) (\(build))"
    }
}

// MARK: - 排除应用页

private struct ExcludedAppsTab: View {
    @Bindable var settings: AppSettings
    @State private var selection: Set<String> = []
    @State private var runningApps: [NSRunningApplication] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 顶部固定标题
            Text("排除的应用")
                .font(.headline)

            Text("这些应用位于最前时，摇晃与按键触发保持静默。全局快捷键不受影响。")
                .font(.caption)
                .foregroundStyle(.secondary)

            // 中间列表：占据剩余空间，内容超出时仅此区域出现滚动条
            List(selection: $selection) {
                ForEach(settings.excludedBundleIDs, id: \.self) { bundleID in
                    ExcludedAppRow(bundleID: bundleID).tag(bundleID)
                }
            }
            .listStyle(.inset)
            .frame(maxHeight: .infinity)
            .onDeleteCommand {
                settings.removeExcludedApps(selection)
                selection.removeAll()
            }

            // 底部固定按钮行
            HStack {
                Menu {
                    ForEach(runningApps, id: \.bundleIdentifier) { app in
                        if let bundleID = app.bundleIdentifier {
                            Button {
                                settings.addExcludedApp(bundleID)
                            } label: {
                                if let icon = app.icon {
                                    Image(nsImage: icon)
                                    Text(app.localizedName ?? bundleID)
                                } else {
                                    Text(app.localizedName ?? bundleID)
                                }
                            }
                        }
                    }
                    if !runningApps.isEmpty { Divider() }
                    Button("选择其他应用…") { chooseApplication() }
                } label: {
                    Label("添加", systemImage: "plus")
                }
                .fixedSize()

                Spacer()

                Button("移除") {
                    settings.removeExcludedApps(selection)
                    selection.removeAll()
                }
                .disabled(selection.isEmpty)
            }
        }
        .padding(16)
        .onAppear { reloadRunningApps() }
    }

    private func reloadRunningApps() {
        runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    private func chooseApplication() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "添加"
        guard panel.runModal() == .OK,
              let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return }
        settings.addExcludedApp(bundleID)
    }
}

/// 单个排除应用条目：图标 + 名称 + bundle ID。
private struct ExcludedAppRow: View {
    let bundleID: String

    private var appURL: URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
    }

    private var displayName: String {
        guard let appURL else { return bundleID }
        let bundle = Bundle(url: appURL)
        return bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? appURL.deletingPathExtension().lastPathComponent
    }

    var body: some View {
        HStack(spacing: 8) {
            if let appURL {
                Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                    .resizable()
                    .frame(width: 20, height: 20)
            } else {
                Image(systemName: "app.dashed")
                    .frame(width: 20, height: 20)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(displayName)
                Text(bundleID)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 快捷键录制

/// 快捷键录制按钮：点击进入录制态，按下组合键即保存，Esc 取消。
private struct ShortcutRecorder: NSViewRepresentable {
    let shortcut: HotKeyShortcut
    let onChange: (HotKeyShortcut) -> Void

    func makeNSView(context: Context) -> ShortcutButton {
        let button = ShortcutButton()
        button.bezelStyle = .rounded
        button.onChange = onChange
        return button
    }

    func updateNSView(_ button: ShortcutButton, context: Context) {
        button.shortcut = shortcut
        button.onChange = onChange
        if !button.recording { button.title = shortcut.label }
    }
}

@MainActor
private final class ShortcutButton: NSButton {
    var shortcut = HotKeyShortcut.standard
    var onChange: ((HotKeyShortcut) -> Void)?
    private(set) var recording = false

    override var acceptsFirstResponder: Bool { true }

    override func mouseDown(with event: NSEvent) {
        recording = true
        title = "按下组合键…"
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        if !recording {
            recording = true
            title = "按下组合键…"
            return
        }
        if event.keyCode == 53 { finish(); return } // Esc 取消
        let flags = HotKeyShortcut.carbonFlags(event.modifierFlags)
        guard flags != 0, let character = event.charactersIgnoringModifiers, !character.isEmpty else {
            title = "请包含修饰键"
            return
        }
        let label = event.keyCode == 49 ? "空格" : character.uppercased()
        onChange?(HotKeyShortcut(keyCode: UInt32(event.keyCode), modifiers: flags, keyLabel: label))
        finish()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func resignFirstResponder() -> Bool {
        finish()
        return super.resignFirstResponder()
    }

    private func finish() {
        recording = false
        title = shortcut.label
    }
}
