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

    /// 该条目是否由文件承诺物化而来（副本落在 `ShelfStore.promiseDirectory`，生命周期由我们负责）。
    var isPromiseCopy = false
    /// 物化完成那一刻的文件标识。回收副本前先比对，避免把同一路径上后来出现的别的文件删掉。
    var promiseFileIdentifier: NSObject?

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
    /// 当前提示的归属标识：撤销时只撤自己那一条。
    @ObservationIgnored private var noticeToken: UUID?
    /// 正在做「移动拖出后核对」的条目：失效清理要跳过它们，避免与核对抢同一条目。
    @ObservationIgnored private var reconcilingItemIDs: Set<UUID> = []
    /// 失效条目清理正在进行中（避免连续呼出时重复扫盘）。
    @ObservationIgnored private var isPruning = false

    var selection: Set<UUID> = []

    /// 展示形态变化时通知窗口控制器调整尺寸。
    @ObservationIgnored var onPresentationChange: (() -> Void)?
    /// 一次拖出结束（`operation` 非空表示确实落到了目标）。
    @ObservationIgnored var onDragOutCompleted: ((NSDragOperation) -> Void)?
    /// 保留档移动拖出：等文件真的离开源位置、条目随之移出后，暂存区若因此变空则回调。
    @ObservationIgnored var onDragOutEmptied: (() -> Void)?

    var isEmpty: Bool { items.isEmpty }
    var count: Int { items.count }

    // MARK: - 承诺副本目录

    /// 承诺物化的专用目录。不直接用系统临时目录的根：那样清理范围说不清，
    /// 也无法在启动时判断哪些文件是我们自己的。
    static var promiseDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("PerchPromises", isDirectory: true)
    }

    /// 启动时清理专用目录里早于 `seconds` 的残留（上次运行遗留、拖出后未回收的副本）。
    /// 启动时没有任何条目引用这些文件；留一段余量是为了不打断上一次运行刚发起的 Finder 拷贝。
    static func purgePromiseDirectory(olderThan seconds: TimeInterval = 600) {
        let manager = FileManager.default
        let directory = promiseDirectory
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: []) else { return }
        let cutoff = Date().addingTimeInterval(-seconds)
        for url in entries {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            guard modified < cutoff else { continue }
            try? manager.removeItem(at: url)
        }
    }

    @discardableResult
    private static func ensurePromiseDirectory() -> URL {
        let directory = promiseDirectory
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }

    private static func fileIdentifier(of url: URL) -> NSObject? {
        (try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier) as? NSObject
    }

    /// 回收一份承诺副本。只删专用目录里的文件，并且文件标识要与物化那一刻一致；
    /// 标识读不到就不删，交给启动清理兜底。
    private static func reclaimPromiseCopy(at url: URL, identifier: NSObject?) {
        let manager = FileManager.default
        let root = promiseDirectory.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(root.hasSuffix("/") ? root : root + "/") else { return }
        guard manager.fileExists(atPath: path) else { return }
        guard let identifier, let current = fileIdentifier(of: url), current.isEqual(identifier) else { return }
        try? manager.removeItem(at: url)
    }

    /// 条目离开暂存区后延迟回收它的承诺副本：留出时间给可能仍在进行的 Finder 拷贝。
    private func schedulePromiseReclaim(for item: ShelfItem) {
        guard item.isPromiseCopy, let url = item.url else { return }
        let identifier = item.promiseFileIdentifier
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard self != nil else { return }
            Self.reclaimPromiseCopy(at: url, identifier: identifier)
        }
    }

    // MARK: - 状态提示

    /// 显示一条提示，并在 `seconds` 秒后自动消失。
    /// 同类提示连续触发时重置计时，避免前一条的计时把后一条提前抹掉。
    /// `token` 用来认领这条提示：并发核对时，撤销只撤自己那一条，不会误伤别人的。
    @discardableResult
    func showNotice(_ text: String, seconds: Double = 2.8, token: UUID = UUID()) -> UUID {
        noticeTask?.cancel()
        notice = text
        noticeToken = token
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            guard !Task.isCancelled, let self, self.notice == text, self.noticeToken == token else { return }
            self.notice = nil
        }
        return token
    }

    func clearNotice() {
        noticeTask?.cancel()
        noticeTask = nil
        notice = nil
        noticeToken = nil
    }

    /// 只撤销自己那条提示；当前提示已经属于别人时什么都不做。
    func clearNotice(ifToken token: UUID) {
        guard noticeToken == token else { return }
        clearNotice()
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
            item.isPromiseCopy = true
            items.append(item)
            // 异步物化文件承诺。副本落在专用目录，条目离开暂存区后由我们回收。
            let dest = Self.ensurePromiseDirectory()
            promise.receivePromisedFiles(atDestination: dest, operationQueue: .main) { [weak self, weak item] fileURL, error in
                MainActor.assumeIsolated {
                    guard let item, let self else { return }
                    if error == nil, !fileURL.path.isEmpty {
                        // 回调迟到也照常接收：条目可能已被判为失败，这里升级回就绪。
                        if item.state == .failed, self.notice == Self.promiseFailureNotice { self.clearNotice() }
                        item.url = fileURL
                        item.state = .ready
                        item.promiseFileIdentifier = Self.fileIdentifier(of: fileURL)
                        self.loadMetadata(for: item, url: fileURL)
                    } else if item.state != .failed {
                        item.state = .failed
                        self.showNotice(Self.promiseFailureNotice)
                    }
                }
            }
            watchPromise(promise, for: item, in: dest)
        }
        if accepted { clearNotice() }
        return accepted
    }

    // MARK: - 承诺物化看护

    private static let promiseFailureNotice = "部分文件未能读取"
    /// 轮询间隔、停滞阈值与总时长兜底。
    private static let promisePollSeconds: Double = 2
    private static let promiseStallSeconds: Double = 90
    private static let promiseCapSeconds: Double = 30 * 60

    /// 看护一次承诺物化：系统对「取消/失败」一定会回调，缺的是「源 App 挂死、回调永不触发」。
    /// 判据是**是否还在写**而不是总时长——大文件导出、云盘按需下载都可能持续好几分钟。
    private func watchPromise(_ promise: NSFilePromiseReceiver, for item: ShelfItem, in directory: URL) {
        Task { [weak self, weak item] in
            let start = Date()
            var lastSignature: WriteSignature?
            var lastChange = start
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.promisePollSeconds))
                guard let self, let item, self.items.contains(where: { $0.id == item.id }) else { return }
                guard item.state == .pending else { return }   // 已就绪或已失败，收工
                let signature = Self.writeSignature(of: promise.fileNames, in: directory)
                if signature != lastSignature {
                    lastSignature = signature
                    lastChange = Date()
                }
                let stalled = Date().timeIntervalSince(lastChange) >= Self.promiseStallSeconds
                let expired = Date().timeIntervalSince(start) >= Self.promiseCapSeconds
                guard stalled || expired else { continue }
                item.state = .failed
                self.showNotice(Self.promiseFailureNotice)
                return
            }
        }
    }

    /// 「写到哪里了」的快照：总字节数与最新修改时间。两者都不变即视为停滞。
    private struct WriteSignature: Equatable {
        var size: Int
        var modified: Date
    }

    private static func writeSignature(of names: [String], in directory: URL) -> WriteSignature? {
        guard !names.isEmpty else { return nil }
        var total = 0
        var latest = Date.distantPast
        for name in names {
            let url = directory.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            total += values.fileSize ?? 0
            if let date = values.contentModificationDate, date > latest { latest = date }
        }
        return WriteSignature(size: total, modified: latest)
    }

    // MARK: - 失效条目清理

    /// 清理源文件已被外部移动或删除的条目。
    ///
    /// 只在「文件确实不存在 + 所在卷仍挂载 + 该卷是本地卷 + 父目录可读」时移除；
    /// 外置盘拔出、网络/云盘离线、权限不足一律保留——这几种情况下 `fileExists` 也会是 false，
    /// 但文件并没有丢。
    func pruneMissingEntries() {
        guard !isPruning, !isDraggingOut else { return }
        let snapshot: [(id: UUID, url: URL)] = items.compactMap { item in
            guard item.state == .ready, let url = item.url, !reconcilingItemIDs.contains(item.id) else { return nil }
            return (item.id, url)
        }
        guard !snapshot.isEmpty else { return }
        isPruning = true
        Task.detached(priority: .utility) {
            let stale = Self.findStaleEntries(in: snapshot)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isPruning = false
                guard !stale.isEmpty else { return }
                self.remove(Set(stale), reclaimPromiseCopies: false)
            }
        }
    }

    /// 扫盘部分不碰主线程状态，因此标成 `nonisolated`，可以在后台任务里直接跑。
    nonisolated private static func findStaleEntries(in snapshot: [(id: UUID, url: URL)]) -> [UUID] {
        let manager = FileManager.default
        let volumes = (manager.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsLocalKey], options: []) ?? [])
            .map { (path: $0.standardizedFileURL.path, url: $0) }
        var stale: [UUID] = []
        for entry in snapshot {
            let path = entry.url.standardizedFileURL.path
            guard !manager.fileExists(atPath: path) else { continue }
            // 父目录还在且可读，才说明「文件真的不在了」，而不是权限或挂载问题。
            let parent = entry.url.deletingLastPathComponent().path
            guard manager.fileExists(atPath: parent), manager.isReadableFile(atPath: parent) else { continue }
            // 取包含该路径的挂载卷；嵌套挂载时取最长前缀。
            let hit = volumes
                .filter { path == $0.path || path.hasPrefix($0.path.hasSuffix("/") ? $0.path : $0.path + "/") }
                .max { $0.path.count < $1.path.count }
            guard let volume = hit?.url else { continue }   // 卷没挂载：保留
            let isLocal = (try? volume.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) ?? false
            guard isLocal else { continue }                 // 网络/云盘卷：保留
            stale.append(entry.id)
        }
        return stale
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
    /// `wasMove` 是**用户的意图**（拖出前按住修饰键决定的语义），不是落点返回的操作掩码。
    /// 是否搬动、何时移出，一律由「源文件是否还在原路径」决定；`operation` 只用来区分
    /// 「落点收下了 move、正在搬运」与「落点是同目录空操作（Finder 回 `.generic`，rawValue 4）」，
    /// 仅影响要不要提示「文件已在原位置」，不参与是否移除的判断。
    func finishDragOut(_ dragged: [ShelfItem],
                       operation: NSDragOperation,
                       wasMove: Bool,
                       removeAfterDragOut: Bool) {
        guard !operation.isEmpty, !dragged.isEmpty else { return }
        if removeAfterDragOut {
            // 默认档：落点收下即移出。条目已经交出去，提示只能靠观察源文件来定。
            remove(Set(dragged.map(\.id)), reclaimPromiseCopies: false)
            if wasMove { reportSameLocationIfUnchanged(dragged, confirmedMove: operation.contains(.move)) }
        } else if wasMove {
            // 保留档：移动拖出后核对原件是否真的离开原路径（跨卷移动是复制 + 删源，
            // 需要给 Finder 一点时间）；拖回自己所在目录时文件不会动，条目按策略保留。
            reconcileMovedDrag(dragged, confirmedMove: operation.contains(.move))
        }
    }

    /// 默认档下的「同目录空操作」提示。
    ///
    /// **松手瞬间不能判断**：跨卷移动是「复制到目标卷 + 删源」，此刻源文件必然还在，
    /// 同步检查 `fileExists` 会把正在搬运的文件误报成「文件已在原位置」。
    /// 这里先给半秒看 Finder 有没有在动（同卷移动是 rename，几毫秒完成）；
    /// 落点没有收下搬运请求、这半秒里也没有任何文件消失，才提示。
    /// 提示挂出后继续盯着：若发现文件其实正在搬走，立即撤销，不能留一句假话在屏幕上。
    private func reportSameLocationIfUnchanged(_ dragged: [ShelfItem], confirmedMove: Bool) {
        let targets = dragged.compactMap(\.url)
        guard !targets.isEmpty else { return }
        let prompt = sameLocationNotice(count: dragged.count)
        let token = UUID()
        let stillExists = Self.exists

        Task { [weak self] in
            var anyVanished = false
            for _ in 0..<12 {
                if targets.contains(where: { !stillExists($0) }) { anyVanished = true; break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard let self, !anyVanished, !confirmedMove else { return }
            self.showNotice(prompt, seconds: 3.0, token: token)
            let deadline = Date().addingTimeInterval(3.0)
            while !Task.isCancelled, Date() < deadline {
                do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
                guard self.notice != nil else { return }
                if targets.contains(where: { !stillExists($0) }) {
                    self.clearNotice(ifToken: token)
                    return
                }
            }
        }
    }

    /// 移动拖出后的核对。
    ///
    /// 真正的搬运动作由 Finder 完成：拖出时用的是普通文件 URL，搬运与同目录空操作
    /// 都归它管。这里只负责收尾——原件确实不在原路径了才把条目移除；
    /// 原件还在就保留，并说明磁盘上什么都没发生。
    ///
    /// **跨卷移动等于「复制到目标卷 + 删源」，耗时随体积线性增长**：几十个大文件
    /// 可能要几分钟，期间源路径一直存在。因此核对不能设固定短时上限——旧实现
    /// 6 秒后就收工，文件随后才搬完，条目就永远留在暂存区。现在改为退避轮询：
    /// 文件消失一条就移除一条。
    ///
    /// 停止条件只有两个：**全部消失**，或**长时间毫无变化**。不再设总时长上限——
    /// 只要还在推进（有文件消失，或源文件仍在被改动）就继续盯；落点确认收下 move 时
    /// 连「长时间无变化」也不放弃，单个大文件跨卷拷贝可能超过半小时。
    ///
    /// - Parameter confirmedMove: AppKit 回传的落点操作含 `.move`。同目录空操作
    ///   Finder 回的是 `.generic`，据此区分「复制还在进行」与「真的没搬」，
    ///   避免往复制中的大文件甩一句「文件已在原位置」。它只影响提示与放弃时机，
    ///   不参与是否移除条目的判断。
    func reconcileMovedDrag(_ dragged: [ShelfItem], confirmedMove: Bool) {
        let targets: [(id: UUID, url: URL)] = dragged.compactMap { item in
            item.url.map { (id: item.id, url: $0) }
        }
        guard !targets.isEmpty else { return }
        let prompt = sameLocationNotice(count: dragged.count)
        let token = UUID()
        let stillExists = Self.exists
        // 核对期间这些条目不参与失效清理，避免两边同时处理同一条目。
        let watched = Set(targets.map(\.id))
        reconcilingItemIDs.formUnion(watched)

        Task { [weak self] in
            defer { self?.reconcilingItemIDs.subtract(watched) }
            // 快速段：先确认 Finder 到底有没有在动。同卷移动是 rename，几毫秒就完成。
            var anyVanishedQuickly = false
            for _ in 0..<12 {
                if targets.contains(where: { !stillExists($0.url) }) {
                    anyVanishedQuickly = true
                    break
                }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }

            guard let self else { return }
            if !anyVanishedQuickly && !confirmedMove {
                // 落点没有收下搬运请求，0.6 秒内也没任何文件消失：同目录空操作。
                self.showNotice(prompt, seconds: 3.0, token: token)
            }

            var remaining = Set(targets.map(\.id))
            remaining.formIntersection(self.items.map(\.id))
            var signatures = Self.signatures(of: targets, in: remaining)
            var lastProgress = Date()
            var poll = 0
            var removedAny = false
            while !remaining.isEmpty {
                if Task.isCancelled { return }
                let gone = Set(targets.filter { remaining.contains($0.id) && !stillExists($0.url) }.map(\.id))
                if !gone.isEmpty {
                    self.clearNotice(ifToken: token)
                    self.remove(gone, reclaimPromiseCopies: false)
                    remaining.subtract(gone)
                    removedAny = true
                    // 用户可能在此期间手动移除了剩余条目：别为已经不存在的条目继续轮询。
                    remaining.formIntersection(self.items.map(\.id))
                    lastProgress = Date()
                    signatures = Self.signatures(of: targets, in: remaining)
                    if remaining.isEmpty { break }
                } else {
                    let current = Self.signatures(of: targets, in: remaining)
                    if current != signatures {
                        signatures = current
                        lastProgress = Date()
                    } else if !confirmedMove,
                              Date().timeIntervalSince(lastProgress) >= Self.reconcileIdleLimit {
                        break   // 长时间毫无变化：同目录空操作，或这次根本搬不动
                    }
                }
                let milliseconds = poll < 10 ? 200 : (poll < 40 ? 500 : 1000)
                do { try await Task.sleep(for: .milliseconds(milliseconds)) } catch { return }
                poll += 1
            }
            if removedAny, self.items.isEmpty { self.onDragOutEmptied?() }
        }
    }

    /// 源文件快照：大小 + 修改时间，用来判断「是否还在被改动」。
    private struct SourceSignature: Equatable {
        var size: Int
        var modified: Date
    }

    /// 长时间毫无变化就放弃核对（仅在落点没有确认 move 时生效）。
    private static let reconcileIdleLimit: TimeInterval = 30 * 60

    private static func signatures(of targets: [(id: UUID, url: URL)], in remaining: Set<UUID>) -> [UUID: SourceSignature] {
        var result: [UUID: SourceSignature] = [:]
        for target in targets where remaining.contains(target.id) {
            guard let values = try? target.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            result[target.id] = SourceSignature(size: values.fileSize ?? 0,
                                                modified: values.contentModificationDate ?? .distantPast)
        }
        return result
    }

    /// - Parameter reclaimPromiseCopies: 是否回收承诺副本。手动移除与清空为 `true`；
    ///   拖出导致的移除为 `false` —— Finder 的拷贝可能仍在进行，副本留到下次启动统一清理。
    func remove(_ ids: Set<UUID>, reclaimPromiseCopies: Bool = true) {
        if reclaimPromiseCopies {
            for item in items where ids.contains(item.id) { schedulePromiseReclaim(for: item) }
        }
        items.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        resetPresentationIfEmpty()
    }

    func clear() {
        for item in items { schedulePromiseReclaim(for: item) }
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
