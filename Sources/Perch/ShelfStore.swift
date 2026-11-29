import AppKit
import Observation

/// 暂存区条目状态。
enum ItemState {
    case pending   // 文件承诺尚未物化
    case ready     // 已就绪，可读取 URL
    case failed    // 读取失败
    var isReady: Bool { self == .ready }
}

/// 暂存区中的一个条目。
@Observable @MainActor
final class ShelfItem: Identifiable {
    let id: UUID
    var url: URL?
    var state: ItemState = .pending
    var isDirectory = false
    var icon: NSImage?
    /// 文件字节数（目录/未就绪时为空），用于头部总计与单元格副标题。
    var byteCount: Int64?

    init(url: URL? = nil, state: ItemState = .pending) {
        self.id = UUID()
        self.url = url
        self.state = state
    }

    var displayName: String { url?.lastPathComponent ?? "文件" }

    /// 单元格副标题：显示体积（目录显示「文件夹」）。
    var displaySubtitle: String {
        if state == .pending { return "正在接收…" }
        if state == .failed { return "不可用" }
        if isDirectory { return "文件夹" }
        guard let byteCount else { return "大小未知" }
        return Self.sizeText(byteCount)
    }

    /// 体积文案的唯一格式化口径。
    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

/// 暂存区展示形态。
enum ShelfPresentation {
    case stack    // 堆叠
    case grid     // 网格展开
    case list     // 列表展开
    var isExpanded: Bool { self == .grid || self == .list }
}

/// 暂存区核心状态。
@Observable @MainActor
final class ShelfStore {
    private(set) var items: [ShelfItem] = []
    var presentation: ShelfPresentation = .stack {
        didSet {
            guard oldValue != presentation else { return }
            onPresentationChange?()
        }
    }
    var isDropTargeted = false
    var isDraggingOut = false
    /// 一行状态提示。**必须由界面渲染**（堆叠态是底部小条、放大态占副标题位、
    /// 空态直接替换提示语），否则用户什么也看不到——之前它只被写入、没人读。
    private(set) var notice: String?

    /// 提示的自动消隐任务（新提示会取消旧的，避免先来的把后来的提前清掉）。
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    var selection: Set<UUID> = []

    /// 展示形态变化时通知窗口控制器调整尺寸。
    @ObservationIgnored var onPresentationChange: (() -> Void)?
    /// 一次拖出结束（`operation` 非空表示确实落到了目标）。
    @ObservationIgnored var onDragOutCompleted: ((NSDragOperation) -> Void)?

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    // MARK: - 状态提示

    /// 显示一条提示，并在 `seconds` 秒后自动消失。
    /// 同类提示连续触发时重置计时，避免前一条的计时把后一条提前抹掉。
    func showNotice(_ text: String, seconds: Double = 2.8) {
        noticeTask?.cancel()
        notice = text
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled, let self, self.notice == text else { return }
            self.notice = nil
        }
    }

    func clearNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        notice = nil
    }

    /// 接收一次拖放，返回是否接受了文件。
    ///
    /// 去重口径：**同一个文件只留一条**，按标准化路径判定。
    /// 旧实现直接 append，同一个文件拖两次就会有两条一模一样的引用，拖出时：
    /// 复制 → 落点收到两条相同 URL；移动 → 第二条文件承诺的源文件已经不在，
    /// 必然报错并残留一条失效条目。重复项仍然算「接住了」（返回 true），
    /// 否则 Finder 会把图标弹回原处，看起来像投放失败。
    /// 同名但不同路径（两个目录里的 report.pdf）不去重：它们是两个不同的文件。
    @discardableResult
    func receive(_ info: NSDraggingInfo) -> Bool {
        guard info.draggingSourceOperationMask.contains(.copy), !isDraggingOut else { return false }
        let objects = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self, NSFilePromiseReceiver.self],
            options: [.urlReadingFileURLsOnly: true]) ?? []
        let urls = objects.compactMap { $0 as? URL }.filter(\.isFileURL)
        let promises = objects.compactMap { $0 as? NSFilePromiseReceiver }

        var accepted = false
        for url in urls {
            accepted = true
            guard !containsDuplicate(of: url) else { continue }
            let item = ShelfItem(url: url, state: .ready)
            items.append(item)
            // 元数据（是否目录、字节数）与图标一律异步加载，不在释放拖放的主线程里做同步磁盘 IO / QuickLook。
            loadMetadata(for: item, url: url)
        }
        for promise in promises {
            accepted = true
            let item = ShelfItem(state: .pending)
            items.append(item)
            // 异步物化文件承诺。
            let dest = FileManager.default.temporaryDirectory
            promise.receivePromisedFiles(atDestination: dest, operationQueue: .main) { [weak self, weak item] fileURL, error in
                MainActor.assumeIsolated {
                    guard let item, let self else { return }
                    if error == nil, !fileURL.path.isEmpty {
                        item.url = fileURL
                        item.state = .ready
                        self.loadMetadata(for: item, url: fileURL)
                    } else {
                        item.state = .failed
                        self.showNotice("部分文件未能读取")
                    }
                }
            }
        }
        if accepted { clearNotice() }
        return accepted
    }

    /// 暂存区里是否已有指向同一个文件的条目（`/a` 与 `/a/.` 视为同一路径）。
    private func containsDuplicate(of url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return items.contains { $0.url?.standardizedFileURL.path == path }
    }

    /// 条目对应的文件此刻是否仍在磁盘上。
    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    /// 「拖回原位置、磁盘上什么都没发生」的提示文案。
    private func sameLocationNotice(count: Int) -> String {
        count == 1 ? "文件已在原位置，未产生改动" : "文件已在原位置，未产生改动（\(count) 个）"
    }

    /// 一次拖出会话结束后的暂存区收尾。
    ///
    /// 判定依据只有 AppKit 给的 `operation`：为空表示这次拖拽被取消（Esc、丢在空白处、
    /// 落点拒绝），什么都没发生，暂存区一律不动 —— 这也是通行判据。
    ///
    /// - 默认档（`removeAfterDragOut`，落点接受即移出）：
    ///   落点既然收下（复制或移动都算），文件就交出去了，条目立即移出。
    ///   否则「拖回原目录」在 Finder 里是空操作，暂存区也毫无反应，看起来像没生效。
    /// - 保留档：复制保留；移动要核对原件是否真的离开原路径
    ///   （跨卷移动是复制 + 删源，Finder 做完需要时间），才移除条目。
    ///
    /// `wasMove` 是**用户的意图**（拖出前是否按住修饰键决定的语义），不是落点返回的操作掩码。
    /// 之前用 `operation.contains(.move)` 判断「Finder 是否搬走了文件」，这是错的：
    /// Finder 对「拖回文件自己所在的目录」返回 `.generic`（rawValue 4），不是 `.move`（16），
    /// 于是保留档的核对分支永远进不去，也就从不出「文件已在原位置」的提示。
    /// 现在只按意图分流，是否真的搬动交给 `reconcileMovedDrag` 轮询源文件是否存在来判断。
    func finishDragOut(_ dragged: [ShelfItem],
                       accepted: Bool,
                       wasMove: Bool,
                       removeAfterDragOut: Bool) {
        guard accepted, !dragged.isEmpty else { return }
        if removeAfterDragOut {
            let stillThere = wasMove && dragged.contains { $0.url.map(Self.exists) ?? false }
            remove(Set(dragged.map(\.id)))
            if stillThere {
                // 同目录移动是 Finder 的空操作：文件本来就在目标位置，磁盘上没有任何改动。
                // 这条提示要活得久一点——暂存区在这之后会变空并被收起，得让人读完。
                showNotice(sameLocationNotice(count: dragged.count), seconds: 3.0)
            }
        } else if wasMove {
            // 保留档：移动拖出后核对原件是否真的离开原路径（跨卷移动是复制 + 删源，
            // 需要给 Finder 一点时间）；拖回自己所在目录时文件不会动，条目按策略保留。
            reconcileMovedDrag(dragged)
        }
    }

    /// 移动拖出后的核对。
    ///
    /// 真正的搬运动作由 Finder 完成：拖出时用的是普通文件 URL，搬运与同目录空操作
    /// 都归它管。这里只负责收尾——原件确实不在原路径了才把条目移除；
    /// 原件还在就保留，并说明磁盘上什么都没发生。
    ///
    /// 判定分两段，因为两种情况的耗时差两个数量级：
    ///  - **快速段**（12 × 50ms ≈ 0.6s）：同卷移动是 rename，几毫秒就完成。这半秒里
    ///    一个文件都没动，基本可以断定落点就是源目录（Finder 空操作），立刻给提示。
    ///    旧实现固定等满 12 × 200ms = 2.4s 才判定，外部体感就是「拖完三四秒才冒提示」。
    ///  - **观察段**（最多再 6s）：万一这半秒只是跨卷复制还没写完，继续按 200ms 粒度盯。
    ///    真搬走了就移出条目，并把刚才那条「未产生改动」撤掉——不能留一句假话在屏幕上。
    func reconcileMovedDrag(_ dragged: [ShelfItem]) {
        let targets: [(id: UUID, url: URL)] = dragged.compactMap { item in
            item.url.map { (id: item.id, url: $0) }
        }
        guard !targets.isEmpty else { return }
        let prompt = sameLocationNotice(count: dragged.count)
        let stillExists = Self.exists

        Task { [weak self] in
            // 快速段：先确认 Finder 到底有没有在动。
            var movedDuringQuickWindow = false
            for _ in 0..<12 {
                if targets.contains(where: { !stillExists($0.url) }) {
                    movedDuringQuickWindow = true
                    break
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }

            guard let self else { return }
            if !movedDuringQuickWindow {
                // 同目录空操作：文件本就在目标位置，磁盘上没有任何改动，立刻说清楚。
                self.showNotice(prompt, seconds: 3.0)
            }

            // 观察段：跨卷移动是复制 + 删源，大文件可能要好几秒。
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline, targets.contains(where: { stillExists($0.url) }) {
                if Task.isCancelled { return }
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }

            let removed = Set(targets.filter { !stillExists($0.url) }.map(\.id))
            guard !removed.isEmpty else { return }
            if !movedDuringQuickWindow, self.notice == prompt { self.clearNotice() }
            self.remove(removed)
        }
    }

    func remove(_ ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        resetPresentationIfEmpty()
    }

    func clear() {
        items.removeAll()
        selection.removeAll()
        resetPresentationIfEmpty()
    }

    /// 清空后回落成「堆叠」形态：否则下次呼出会看到一个放大却空荡荡的暂存区。
    private func resetPresentationIfEmpty() {
        guard items.isEmpty, presentation != .stack else { return }
        presentation = .stack
    }

    func select(_ id: UUID, extending: Bool) {
        if extending {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
        } else {
            selection = [id]
        }
    }

    // MARK: - 放大态操作

    /// 标题：「N 个文件」
    var countLabel: String { "\(items.count) 个文件" }

    /// 副标题：有选中显示选中统计，否则显示总体积。
    var summaryText: String {
        if !selection.isEmpty {
            let selected = items.filter { selection.contains($0.id) }
            let size = Self.totalSize(of: selected) ?? "大小未知"
            return "已选择 \(selected.count) 个文件 · \(size)"
        }
        if !items.isEmpty, let size = Self.totalSize(of: items) {
            return size
        }
        return "拖动文件以取出"
    }

    /// 一组条目的合计体积；有任何一条还没读出体积就返回 nil（不显示半截总数）。
    private static func totalSize(of items: [ShelfItem]) -> String? {
        let sizes = items.compactMap(\.byteCount)
        guard !sizes.isEmpty, sizes.count == items.count else { return nil }
        return ShelfItem.sizeText(sizes.reduce(0, +))
    }

    /// 切换展示形态（放大/堆叠/网格/列表）。空暂存区不允许放大。
    func present(_ mode: ShelfPresentation) {
        guard !items.isEmpty else { return }
        guard presentation != mode else { return }
        selection.removeAll()
        presentation = mode
    }

    /// 返回上一级（「返回文件堆叠」）。
    func goBack() { present(.stack) }

    func selectAll() { selection = Set(items.map(\.id)) }

    func removeSelection() {
        guard !selection.isEmpty else { return }
        remove(selection)
    }

    /// 一次拖拽要带出哪些文件：
    /// - `.all`（堆叠态）：整堆一起拖出，任何一个未就绪就整体不可拖（避免拖出半个堆）；
    /// - `.item(id)`：按下的条目在**多选集合里**时，带出全部选中项；否则只带它自己。
    func dragItems(for scope: ShelfDragScope) -> [ShelfItem] {
        switch scope {
        case .all:
            return !items.isEmpty && items.allSatisfy({ $0.state.isReady }) ? items : []
        case .item(let id):
            guard let item = items.first(where: { $0.id == id }), item.state.isReady else { return [] }
            guard selection.contains(id) else { return [item] }
            let selected = items.filter { selection.contains($0.id) }
            return selected.allSatisfy({ $0.state.isReady }) ? selected : []
        }
    }

    /// 拖出/复制/快速查看的作用范围：有选中取选中，否则取全部；只留磁盘上还在的文件。
    var exportURLs: [URL] {
        let scope = selection.isEmpty ? items : items.filter { selection.contains($0.id) }
        return scope.compactMap(\.url).filter(Self.exists)
    }

    /// 双击打开（目录在 Finder 中打开）。
    func open(_ id: UUID) {
        guard let item = items.first(where: { $0.id == id }), let url = item.url else { return }
        NSWorkspace.shared.open(url)
    }

    /// 异步加载条目元数据：是否目录、字节数、图标。
    /// 磁盘 IO（`resourceValues`）与类型解析都放后台，只在主线程生成图标——
    /// 释放拖放文件时不再同步卡主线程（QuickLook 缩略图是这里最重的开销）。
    private func loadMetadata(for item: ShelfItem, url: URL) {
        Task.detached(priority: .utility) {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentTypeKey])
            let isDir = values?.isDirectory ?? false
            let size = values?.fileSize
            let contentType = values?.contentType
            await MainActor.run { [weak item] in
                guard let item else { return }
                item.isDirectory = isDir
                if let size { item.byteCount = Int64(size) }
                // 图标必须在主线程取（NSWorkspace 图标 API 非线程安全）。
                if let contentType { item.icon = NSWorkspace.shared.icon(for: contentType) }
            }
        }
    }
}
