import AppKit
@preconcurrency import ApplicationServices
import Observation

enum ActivationReason { case shake, modifier, topZone, manual }

/// 全局拖拽观察服务。
///
/// 摇晃判定采用「增量换向积分 + 形态校验」，判定思路：
///
///  1. **拖拽会话判定**：只监听鼠标事件（不需要辅助功能权限）。是否真在拖东西 =
///     **本次按下之后** drag 粘贴板 changeCount 才发生变化，且此时粘贴板确实有类型。
///     注意：绝不能拿「粘贴板上已有条目」当判据——drag 粘贴板归上一个拖拽源所有，
///     拖拽结束后常常残留 types（实测本机常驻 public.file-url / NSFilenamesPboardType），
///     那样会把桌面框选、拖窗口、选文本全判成「在拖文件」，晃两下就弹暂存区。
///  2. **双轴独立积分**：x、y 各跑一个换向状态机，任一轴够分即触发（竖向晃也有效）。
///  3. **换向记账**：指针每完成一个「峰 → 反向峰」的行程记一笔，权重 = 峰峰值 / 40pt。
///     所以**晃得幅度大、晃得慢也算数**——旧算法固定 35pt 行程门槛，小幅慢晃直接被吞。
///  4. **时间衰减**：每笔按 exp(-Δt/0.75s) 衰减，得分为各笔之和。判定是时间驱动的，
///     对采样率不敏感，也没有「样本数 ≥ N」这种绑定采样密度的隐性门槛。
///  5. **形态校验**：窗口内「总行程 / 跨度」必须 ≥ 2.6，即必须真的在原地来回。
///     横穿屏幕的绕行、弧线拖动、甩过头回拉这些动作形态因子都接近 1，不会误触。
///  6. **采样兜底**：确认拖拽后另起 60 Hz 采样（Timer 跑在 .common，拖拽模态循环里也活着），
///     兜住部分应用拖拽事件稀疏/合并的情况；仅在拖拽会话内运行，空闲零开销。
@Observable @MainActor
final class DragObservationService {
    private(set) var hasAccessibilityTrust = false

    @ObservationIgnored var onActivation: ((ActivationReason, CGPoint) -> Void)?
    /// 拖拽会话起止通知：用来在拖拽期间显示/收起顶部投放提示（顶部投放目标）。
    @ObservationIgnored var onDragActivityChanged: ((Bool) -> Void)?
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let dragPasteboard = NSPasteboard(name: .drag)
    @ObservationIgnored private var monitors: [Any] = []
    @ObservationIgnored private var sampler: Timer?
    @ObservationIgnored private var samplerIsHighFrequency = false
    @ObservationIgnored private var tickCount = 0

    // MARK: 会话状态
    @ObservationIgnored private var mouseDownPoint: CGPoint = .zero
    @ObservationIgnored private var baselineChangeCount = 0
    @ObservationIgnored private var isDraggingContent = false
    /// 这次按下发生在 Perch 自己的窗口里（从暂存区往外拖），不参与触发。
    @ObservationIgnored private var isOwnWindowSession = false
    /// 本场鼠标会话是否仍然存在（用于「只通知一次起止」）。
    @ObservationIgnored private var sessionActive = false
    /// 拖拽源应用（确认拖拽时取一次，避免 60 Hz 轮询 frontmostApplication 的 IPC 开销）。
    @ObservationIgnored private var sourceBundleID: String?
    @ObservationIgnored private var fired = false
    @ObservationIgnored private var lastTriggered: TimeInterval = -.infinity

    // MARK: 双轴换向积分
    @ObservationIgnored private var xAxis = ShakeTracker(noiseGate: 13, threshold: 1.9)
    @ObservationIgnored private var yAxis = ShakeTracker(noiseGate: 13, threshold: 1.9)

    /// 两次触发的最小间隔（秒）。
    @ObservationIgnored private let cooldown: TimeInterval = 0.8

    init(settings: AppSettings) {
        self.settings = settings
    }

    func start() {
        guard monitors.isEmpty else { return }
        hasAccessibilityTrust = AXIsProcessTrusted()
        perchLog("DragObservation.start, AXIsProcessTrusted=\(hasAccessibilityTrust)")
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseDragged, .leftMouseUp]
        if let m = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
        }) { monitors.append(m) }
        if let m = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] e in
            MainActor.assumeIsolated { self?.handle(e) }
            return e
        }) { monitors.append(m) }
    }

    func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors.removeAll()
        endSession()
    }

    /// 仅刷新辅助功能授权状态，不触发系统弹窗。
    func refreshPermission() { hasAccessibilityTrust = AXIsProcessTrusted() }

    /// 请求辅助功能授权（带系统 prompt）。仅在首次启动或用户明确点击时调用。
    func requestAccessibilityTrust() {
        let promptKey = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let opts = [promptKey: true] as CFDictionary
        hasAccessibilityTrust = AXIsProcessTrustedWithOptions(opts)
    }

    // MARK: - 事件处理

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown: beginSession(startedInOwnWindow: event.window != nil)
        case .leftMouseDragged: dragged(event)
        case .leftMouseUp: endSession()
        default: break
        }
    }

    private func beginSession(startedInOwnWindow: Bool) {
        mouseDownPoint = NSEvent.mouseLocation
        baselineChangeCount = dragPasteboard.changeCount
        isDraggingContent = false
        isOwnWindowSession = startedInOwnWindow
        sessionActive = true
        sourceBundleID = nil
        fired = false
        let s = settings.sensitivity
        xAxis = ShakeTracker(noiseGate: s.noiseGate, threshold: s.threshold)
        yAxis = ShakeTracker(noiseGate: s.noiseGate, threshold: s.threshold)
        // 按下阶段只跑低频确认采样：普通点击/框选/拖窗口不会白白跑 60Hz。
        startSampler(highFrequency: false)
    }

    private func endSession() {
        stopSampler()
        xAxis.reset()
        yAxis.reset()
        isDraggingContent = false
        isOwnWindowSession = false
        sourceBundleID = nil
        fired = false
        if sessionActive {
            sessionActive = false
            onDragActivityChanged?(false)
        }
    }

    /// 拖拽中每个 Dragged 采样点。
    private func dragged(_ event: NSEvent) {
        let point = NSEvent.mouseLocation
        confirmDragIfNeeded(at: point)
        guard isDraggingContent else { return }
        evaluate(point, at: event.timestamp)
    }

    /// 判断这次按下到底是不是「在拖内容」。
    ///
    /// 只认一个信号：**本次按下之后** drag 粘贴板 changeCount 才变，且粘贴板有类型。
    /// 原因见文件头注释：drag 粘贴板会残留上一个拖拽源的 types，
    /// 拿「粘贴板上已有条目」当判据会让桌面框选/拖窗口/选文本全部误判。
    private func confirmDragIfNeeded(at point: CGPoint) {
        guard !isDraggingContent, !isOwnWindowSession else { return }
        // 1) 必须已经离开按下点一小段距离（排除「按下就声明类型的视图」里的原地点击）。
        guard hypot(point.x - mouseDownPoint.x, point.y - mouseDownPoint.y) >= 8 else { return }
        // 2) 必须是本次会话内新发生的声明（changeCount 相对按下时变化）。
        guard dragPasteboard.changeCount != baselineChangeCount else { return }
        // 3) 且此刻粘贴板上真有类型（排除「清空后还没来得及声明」的瞬时态）。
        guard !(dragPasteboard.types?.isEmpty ?? true) else { return }

        isDraggingContent = true
        sourceBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        onDragActivityChanged?(true)
        // 拖拽真正开始之前的位移（按下抖动、框选起始段）一律不计分：从零开始记。
        let s = settings.sensitivity
        xAxis = ShakeTracker(noiseGate: s.noiseGate, threshold: s.threshold)
        yAxis = ShakeTracker(noiseGate: s.noiseGate, threshold: s.threshold)
        // 确认是拖文件后，才升级到 60Hz 采样兜底（拖拽事件稀疏/合并的应用）。
        startSampler(highFrequency: true)
        perchLog("drag session confirmed, source=\(sourceBundleID ?? "nil")")
    }

    // MARK: - 采样兜底

    /// 启动采样定时器。`highFrequency` 决定 60Hz（确认拖拽后）还是 20Hz（按下未确认阶段）。
    /// 20Hz 只用来查粘贴板确认「是否在拖文件」，普通点击/框选/拖窗口不会触发 60Hz 空转。
    private func startSampler(highFrequency: Bool) {
        if sampler != nil, samplerIsHighFrequency == highFrequency { return }
        sampler?.invalidate()
        sampler = nil
        samplerIsHighFrequency = highFrequency
        tickCount = 0
        let interval = highFrequency ? 1.0 / 60.0 : 1.0 / 20.0
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick(highFrequency: highFrequency) }
        }
        // .common：拖拽会话、菜单跟踪等模态循环里也继续跑。
        RunLoop.main.add(timer, forMode: .common)
        sampler = timer
    }

    private func stopSampler() {
        sampler?.invalidate()
        sampler = nil
        samplerIsHighFrequency = false
    }

    private func tick(highFrequency: Bool) {
        // 松手（含 mouseUp 事件丢失的情况）立即收摊，避免手势锁死到下次按下。
        guard NSEvent.pressedMouseButtons & 0x1 != 0 else {
            endSession()
            return
        }
        tickCount &+= 1
        let point = NSEvent.mouseLocation
        if !isDraggingContent {
            // 低频阶段：每次 tick 都查一次粘贴板（本来就是 20Hz），确认是否在拖文件。
            confirmDragIfNeeded(at: point)
            return
        }
        // 已确认拖拽：高频阶段，喂摇晃积分判定。
        guard highFrequency else { return }
        evaluate(point, at: ProcessInfo.processInfo.systemUptime)
    }

    // MARK: - 判定

    private func evaluate(_ point: CGPoint, at time: TimeInterval) {
        guard !fired, isDraggingContent else { return }
        // 任意屏幕都响应（旧实现只认内置屏，外接屏上晃死不出来）；
        // 缝隙用「最近屏幕」兜住，不要求严格命中某块屏的 frame。
        guard ScreenGeometry.screen(for: point) != nil else { return }
        guard !settings.excludes(sourceBundleID) else { return }
        guard time - lastTriggered >= cooldown else { return }

        // 顶部投放不走几何判定：顶部投放区本身就是一个注册了拖放的窗口，
        // 由 TopDropZone 在悬停/松手时回调（旧的是 24pt 窄带 + 窗口开在光标外 12pt，必落空）。
        if settings.modifierEnabled,
           NSEvent.modifierFlags.contains(settings.modifier.flag) {
            activate(.modifier, point: point, time: time)
            return
        }
        guard settings.shakeEnabled else { return }

        xAxis.feed(point.x, at: time)
        yAxis.feed(point.y, at: time)
        let shakeX = xAxis.shouldFire(at: time)
        let shakeY = shakeX ? false : yAxis.shouldFire(at: time)
        if shakeX || shakeY {
            let axis = shakeX ? xAxis : yAxis
            perchLog(String(format: "shake fired axis=%@ score=%.2f marks=%d form=%.2f sensitivity=%@",
                         shakeX ? "x" : "y", axis.score(at: time), axis.markCount,
                         axis.formFactor, settings.sensitivity.rawValue))
            activate(.shake, point: point, time: time)
        }
    }

    private func activate(_ reason: ActivationReason, point: CGPoint, time: TimeInterval) {
        fired = true
        lastTriggered = time
        xAxis.reset()
        yAxis.reset()
        perchLog("activate reason=\(reason) at \(point)")
        onActivation?(reason, point)
    }
}

// MARK: - 单轴换向积分

/// 单轴摇晃状态机。
///
/// 状态是常数级：上次采样值、当前方向的极值、方向、换向记账、近 0.9 s 采样。
/// 每次采样 O(1)（记账裁剪与形态校验都是常数规模），判定完全由时间驱动，
/// 采样密一点稀一点不影响结果——这是相对「固定窗口数反转次数」的关键改进。
struct ShakeTracker {
    /// 单段最小行程（点）：一次换向后至少走这么远才算换向，排除手抖与对位微调。
    var noiseGate: CGFloat
    /// 触发所需得分。
    var threshold: CGFloat

    /// 得分时间常数（秒）。半衰期约 0.52 s。
    static let timeConstant: TimeInterval = 0.75
    /// 权重归一化基准：一个 40pt 的来回算 1 分。
    static let referenceSwing: CGFloat = 40
    /// 单笔权重上下限：很小或很大的幅度都不会压过「换向次数」本身太多。
    static let minWeight: CGFloat = 0.4
    static let maxWeight: CGFloat = 2.0
    /// 形态校验窗口（秒）与「总行程 / 跨度」下限。
    static let shapeWindow: TimeInterval = 0.9
    static let shapeFloor: CGFloat = 2.6
    /// 至少要有两笔换向，单次甩动不会触发。
    static let minMarks = 2

    private var lastValue: CGFloat?
    private var lastTime: TimeInterval = -.infinity
    private var direction = 0            // -1 / 0 / 1
    private var extreme: CGFloat = 0     // 当前方向上的极值
    private var extremeTime: TimeInterval = 0
    private var previousExtreme: CGFloat = 0   // 上一个方向的极值，用来量峰峰值
    private var marks: [(time: TimeInterval, weight: CGFloat)] = []
    private var recent: [(time: TimeInterval, value: CGFloat)] = []

    init(noiseGate: CGFloat, threshold: CGFloat) {
        self.noiseGate = noiseGate
        self.threshold = threshold
    }

    var markCount: Int { marks.count }

    mutating func reset() {
        lastValue = nil
        lastTime = -.infinity
        direction = 0
        extreme = 0
        previousExtreme = 0
        marks.removeAll(keepingCapacity: true)
        recent.removeAll(keepingCapacity: true)
    }

    mutating func feed(_ value: CGFloat, at time: TimeInterval) {
        // 事件与定时器双源、时间基一致；乱序或重复点直接丢弃。
        guard time >= lastTime else { return }
        lastTime = time

        recent.append((time, value))
        if let first = recent.first, time - first.time > Self.shapeWindow {
            recent.removeAll { time - $0.time > Self.shapeWindow }
        }

        guard let previous = lastValue else {
            lastValue = value
            extreme = value
            previousExtreme = value
            return
        }
        lastValue = value
        if value == previous { return }

        switch direction {
        case 0:
            // 初始方向只需几点的位移即可确立；真正计分仍要求换向后走出 noiseGate。
            // （若要求初始位移就达到 noiseGate，幅度不足它一半的来回永远建不起方向 → 完全失灵）
            let delta = value - previousExtreme
            if abs(delta) >= 3 {
                direction = delta > 0 ? 1 : -1
                extreme = value
                extremeTime = time
            }
        case 1:
            if value > extreme {
                extreme = value
                extremeTime = time
            } else if extreme - value >= noiseGate {
                record(swing: extreme - previousExtreme, at: extremeTime)
                previousExtreme = extreme
                extreme = value
                extremeTime = time
                direction = -1
            }
        default:
            if value < extreme {
                extreme = value
                extremeTime = time
            } else if value - extreme >= noiseGate {
                record(swing: previousExtreme - extreme, at: extremeTime)
                previousExtreme = extreme
                extreme = value
                extremeTime = time
                direction = 1
            }
        }

        // 只留下还对得分有贡献的记账（5τ 之后衰减到 < 1%）。
        if let first = marks.first, time - first.time > Self.timeConstant * 5 {
            marks.removeAll { time - $0.time > Self.timeConstant * 5 }
        }
    }

    private mutating func record(swing: CGFloat, at time: TimeInterval) {
        let weight = min(Self.maxWeight, max(Self.minWeight, abs(swing) / Self.referenceSwing))
        marks.append((time, weight))
    }

    func score(at time: TimeInterval) -> CGFloat {
        marks.reduce(0) { $0 + $1.weight * CGFloat(exp(-(time - $1.time) / Self.timeConstant)) }
    }

    /// 窗口内「总行程 / 跨度」。原地往返远大于 1；直线拖行、绕行、弧线接近 1。
    var formFactor: CGFloat {
        guard recent.count > 2 else { return .infinity }
        var path: CGFloat = 0
        var low = recent[0].value
        var high = recent[0].value
        for index in 1..<recent.count {
            let value = recent[index].value
            path += abs(value - recent[index - 1].value)
            low = min(low, value)
            high = max(high, value)
        }
        let span = high - low
        // 跨度太小时比值没有意义，直接放行（得分本身已经保证了幅度）。
        guard span >= Self.referenceSwing * 0.3 else { return .infinity }
        return path / span
    }

    /// 至少两笔换向 + 得分过阈值 + 形态是原地往返。
    func shouldFire(at time: TimeInterval) -> Bool {
        guard marks.count >= Self.minMarks else { return false }
        guard score(at: time) >= threshold else { return false }
        return formFactor >= Self.shapeFloor
    }
}
