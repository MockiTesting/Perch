import SwiftUI
import AppKit

/// 暂存区布局常量。
enum ShelfLayout {
    static let stackSize = CGSize(width: 200, height: 220)
    /// 高度按「刚好容纳两行网格」定：两行 146 + 间距 10 + 上下留白 = 320，可用高度 340，
    /// 所以两行不出现滚动条；三行才会溢出（对齐用户预期：3 行及以上才滚动）。
    static let expandedSize = CGSize(width: 500, height: 392)
    static let cornerRadius: CGFloat = 26
    static let headerButtonSize: CGFloat = 25          // 避免按钮突出圆角外
    static var headerButtonInset: CGFloat { max(0, cornerRadius - headerButtonSize / 2) }
    static let shadowInset: CGFloat = 20
    static let capsuleCornerRadius: CGFloat = 10
    static let capsuleSize = CGSize(width: 108, height: 20)
    static let handleSize = CGSize(width: 100, height: 16)
    static let handleTopInset: CGFloat = 2
    /// 放大态标题是「数量 + 体积」两行，比单个按钮高，头部因此略高一点。
    static let expandedHeaderHeight: CGFloat = 30
    static let gridMinimumItemWidth: CGFloat = 128
    static let gridColumnSpacing: CGFloat = 10
    static let gridItemHeight: CGFloat = 146
    static let gridRowSpacing: CGFloat = 10
    static let listRowHeight: CGFloat = 54
    static var emptyStateVerticalOffset: CGFloat { (headerButtonInset + headerButtonSize + 8 - 12) / 2 }
}

/// 选中色：系统强调色在「非 key 的玻璃」上容易发灰，单独定一个稳定的色调。
func shelfSelectionFill(for scheme: ColorScheme) -> Color {
    Color.accentColor.opacity(scheme == .dark ? 0.38 : 0.22)
}

/// 暂存区内容视图。
struct ShelfView: View {
    @Bindable var store: ShelfStore
    let settings: AppSettings
    let onClose: () -> Void
    let onBack: () -> Void
    let onPresent: (ShelfPresentation) -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            header
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: store.presentation.isExpanded ? ShelfLayout.expandedSize.width : ShelfLayout.stackSize.width,
               height: store.presentation.isExpanded ? ShelfLayout.expandedSize.height : ShelfLayout.stackSize.height)
        .overlay {
            // 拖拽悬停时出现的蓝色描边（仅悬停期间，带呼吸动画）。
            ShelfDropBorder(isTargeted: store.isDropTargeted)
                .allowsHitTesting(false)
        }
    }

    // MARK: - 头部（堆叠态=关闭+清空；放大态=返回+数量/体积+网格/列表+清空+关闭）

    private var header: some View {
        HStack(spacing: 8) {
            if store.presentation.isExpanded {
                headerButton("chevron.left", help: "返回文件堆叠") { onBack() }
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.countLabel)
                        .font(.system(size: 14, weight: .semibold))
                        .truncationMode(.middle)
                    Text(store.notice ?? store.summaryText)
                        .font(.system(size: 11))
                        .foregroundStyle(store.notice == nil ? Color.secondary : Color.accentColor)
                        .lineLimit(1)
                }
                .lineLimit(1)
                .layoutPriority(1)

                Spacer(minLength: 8)

                layoutButton("square.grid.2x2", mode: .grid, help: "缩略图网格")
                layoutButton("list.bullet", mode: .list, help: "文件列表")
                clearButton
                closeButton
            } else {
                closeButton
                Spacer(minLength: 8)
                clearButton
            }
        }
        .frame(height: store.presentation.isExpanded ? ShelfLayout.expandedHeaderHeight : ShelfLayout.headerButtonSize)
        .padding(.horizontal, ShelfLayout.headerButtonInset)
        .padding(.top, ShelfLayout.headerButtonInset)
        .padding(.bottom, 8)
    }

    private func headerButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .semibold))
                .frame(width: ShelfLayout.headerButtonSize, height: ShelfLayout.headerButtonSize)
        }
        .buttonStyle(ShelfSolidButtonStyle())
        .help(help)
    }

    /// 关闭（不动已暂存的文件，下次呼出仍在）。两种形态里都在头部最右、清空之后。
    private var closeButton: some View {
        headerButton("xmark", help: "关闭暂存区（已暂存的文件保留，下次呼出仍在）") { onClose() }
    }

    /// 清空暂存区（`xmark.bin` + destructive 语义：平时是普通灰，
    /// hover/按下才转红）。暂存区里只是文件引用，不会删到磁盘上的文件。
    /// 堆叠态与放大态共用，位置都在头部右侧、关闭按钮之前。
    private var clearButton: some View {
        Button { store.clear() } label: {
            Image(systemName: "xmark.bin")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: ShelfLayout.headerButtonSize, height: ShelfLayout.headerButtonSize)
        }
        .buttonStyle(ShelfSolidButtonStyle(destructive: true))
        .disabled(store.isEmpty)
        .opacity(store.isEmpty ? 0.4 : 1)
        .help("清空暂存区")
    }

    private func layoutButton(_ symbol: String, mode: ShelfPresentation, help: String) -> some View {
        Button { onPresent(mode) } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .frame(width: ShelfLayout.headerButtonSize, height: ShelfLayout.headerButtonSize)
        }
        .buttonStyle(ShelfSolidButtonStyle(selected: store.presentation == mode))
        .help(help)
        .accessibilityAddTraits(store.presentation == mode ? .isSelected : [])
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        if store.isEmpty {
            emptyState
        } else if store.presentation == .stack {
            stackContent
        } else {
            browser
        }
    }

    private var emptyState: some View {
        Group {
            if let notice = store.notice {
                // 空态是「同目录移动」最主要的落点：条目被移出后架子变空，
                // 这时那行提示就是唯一能说明「刚才什么都没发生」的信息。
                Text(notice)
                    .font(.system(size: 12.5, weight: .medium))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .frame(width: ShelfLayout.stackSize.width - 36)
            } else {
                Text(store.isDropTargeted ? "松手，放在这里" : "拖入文件或文件夹")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
        }
        .offset(y: -ShelfLayout.emptyStateVerticalOffset)
        .animation(.easeInOut(duration: 0.16), value: store.notice)
    }

    /// 堆叠态的一行提示：浮在数量胶囊上方，不参与布局（免得把堆叠图标挤小）。
    private func noticeToast(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background {
                Capsule(style: .continuous)
                    .fill(.regularMaterial)
                    .overlay {
                        Capsule(style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    }
            }
            .frame(maxWidth: ShelfLayout.stackSize.width - 24)
            .allowsHitTesting(false)
            .transition(.opacity)
    }

    private var stackContent: some View {
        VStack(spacing: 8) {
            // 堆叠态同样可拖出：一次带出整堆（`.all` 作用域）。
            DraggableFileView(store: store, scope: .all, settings: settings) {
                FileStackArtwork(items: store.items)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .help("拖动堆叠，一次取出全部文件")

            // 数量胶囊 → 展开网格（点它进入网格，而不是循环切形态）
            Button { onPresent(.grid) } label: {
                HStack(spacing: 7) {
                    Text(store.countLabel).font(.system(size: 13, weight: .medium))
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 13)
                .frame(height: 32)
            }
            .buttonStyle(ShelfSolidButtonStyle())
            .help("展开，查看和拖出单个文件")
            .padding(.bottom, 12)
        }
        .padding(.top, 4)
        .overlay(alignment: .bottom) {
            // 条目还在（关闭档保留、或部分文件不可用）时提示就只能浮在胶囊上方。
            if let notice = store.notice {
                noticeToast(notice)
                    .padding(.bottom, 48)
            }
        }
        .animation(.easeInOut(duration: 0.16), value: store.notice)
    }

    private var browser: some View {
        ScrollView {
            if store.presentation == .grid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: ShelfLayout.gridMinimumItemWidth),
                                            spacing: ShelfLayout.gridColumnSpacing)],
                          spacing: ShelfLayout.gridRowSpacing) {
                    ForEach(store.items) { item in
                        fileCell(item, grid: true)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 10)
            } else {
                LazyVStack(spacing: 6) {
                    ForEach(store.items) { item in
                        fileCell(item, grid: false)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .scrollIndicators(.automatic)
        .padding(.horizontal, 12)
    }

    private func fileCell(_ item: ShelfItem, grid: Bool) -> some View {
        // 整块单元格都是拖拽区域：按下的点落在图标、名称、副标题、空白处都一样。
        // 选中/双击/拖出全部由 FileDragView 处理（此处不再挂任何 SwiftUI 手势，
        // 否则手势识别器会与原生 mouseDown/mouseDragged 抢同一次按下事件）。
        DraggableFileView(store: store, scope: .item(item.id), settings: settings) {
            Group {
                if grid { gridTile(item) } else { listRow(item) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                if store.selection.contains(item.id) {
                    RoundedRectangle(cornerRadius: 16).fill(shelfSelectionFill(for: colorScheme))
                }
            }
        }
        .frame(height: grid ? ShelfLayout.gridItemHeight : ShelfLayout.listRowHeight)
        .help(item.displayName)
    }

    private func gridTile(_ item: ShelfItem) -> some View {
        VStack(spacing: 6) {
            Image(nsImage: item.icon ?? Self.placeholderIcon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 96, height: 72)
            Text(item.displayName)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(item.displaySubtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func listRow(_ item: ShelfItem) -> some View {
        HStack(spacing: 12) {
            Image(nsImage: item.icon ?? Self.placeholderIcon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 34, height: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.displayName)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.displaySubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
    }

    private static var placeholderIcon: NSImage {
        NSImage(systemSymbolName: "doc", accessibilityDescription: nil) ?? NSImage()
    }
}

/// 堆叠态文件影像的比例。
/// 做法是「最多 5 张 144pt 图标按固定角度/位移铺开，再整体缩放到可用空间」，
/// 所以面板只有 200×220 时图标也接近 95pt；Perch 之前固定 52pt，明显偏小。
struct FileStackArtwork: View {
    let items: [ShelfItem]
    private static let angles: [Double] = [-12, 10, -8, 5, 0]
    private static let offsets: [CGFloat] = [-10, 9, -7, 5, 0]
    private static let artworkSize = CGSize(width: 170, height: 180)
    private static var placeholder: NSImage {
        NSImage(systemSymbolName: "doc", accessibilityDescription: nil) ?? NSImage()
    }

    var body: some View {
        GeometryReader { geometry in
            let shown = Array(items.suffix(Self.angles.count))
            ZStack {
                ForEach(Array(shown.enumerated()), id: \.element.id) { index, item in
                    // depth 让最新的那张落在 0° / 不偏移的位置。
                    let depth = index + Self.angles.count - shown.count
                    Image(nsImage: item.icon ?? Self.placeholder)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 144, height: 144)
                        .fixedSize()
                        .rotationEffect(.degrees(Self.angles[depth]))
                        .offset(x: Self.offsets[depth],
                                y: CGFloat(shown.count - index - 1) * 2)
                }
            }
            .frame(width: Self.artworkSize.width, height: Self.artworkSize.height)
            .fixedSize()
            .scaleEffect(min(1, max(0, min(geometry.size.width / Self.artworkSize.width,
                                           geometry.size.height / Self.artworkSize.height))))
            .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .accessibilityHidden(true)
    }
}

/// 实心按钮样式（胶囊底 + hover + 选中态，深色/浅色自适应）。
struct ShelfSolidButtonStyle: ButtonStyle {
    var selected = false
    /// 破坏性操作（清空暂存区）：平时与普通按钮一致，hover/按下才转红。
    var destructive = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let hot = hovered || configuration.isPressed
        configuration.label
            .foregroundStyle(foreground(hot: hot))
            .background {
                if selected {
                    shelfSelectionFill(for: scheme)
                } else if destructive && hot {
                    Capsule().fill(Color.red.opacity(scheme == .dark ? 0.22 : 0.14))
                } else {
                    Capsule().fill(fill(isPressed: configuration.isPressed))
                }
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .onHover { hovered = $0 }
    }

    private func foreground(hot: Bool) -> Color {
        if destructive && hot && isEnabled { return .red }
        let base = scheme == .dark ? Color.white.opacity(0.9) : Color.black.opacity(0.65)
        return isEnabled ? base : base.opacity(0.35)
    }

    private func fill(isPressed: Bool) -> Color {
        if scheme == .dark {
            if isPressed { return Color(white: 0.19) }
            if hovered { return Color(white: 0.36) }
            return Color(white: 0.27)
        } else {
            if isPressed { return Color(white: 0.73) }
            if hovered { return Color(white: 0.82) }
            return Color(white: 0.90)
        }
    }
}

/// 拖拽悬停描边：只有蓝色描边在呼吸，玻璃与内容不动。
struct ShelfDropBorder: View {
    let isTargeted: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var blueOutline: some View {
        RoundedRectangle(cornerRadius: ShelfLayout.cornerRadius)
            .strokeBorder(Color(nsColor: .systemBlue), lineWidth: 5)
    }

    var body: some View {
        ZStack {
            if isTargeted {
                Group {
                    if reduceMotion {
                        blueOutline.opacity(0.9)
                    } else {
                        blueOutline.phaseAnimator([0.5, 1.0]) { outline, opacity in
                            outline.opacity(opacity)
                        } animation: { _ in
                            .easeInOut(duration: 0.9)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isTargeted)
    }
}

/// 收起态迷你胶囊视图：有文件时只显示数量，空时不显示任何内容（仅剩把手横线）。
/// 数量本身就是「点击展开」的提示，再放一个托盘图标只会挤在小胶囊里显得多余。
/// 注意：这里不再自己画一层材质——底板（毛玻璃 + 外侧描边）由窗口统一提供，
/// 叠第二层材质会让胶囊看起来比面板更亮（胶囊内只有内容）。
struct ShelfCapsuleView: View {
    @Bindable var store: ShelfStore

    var body: some View {
        Group {
            if store.isEmpty {
                EmptyView()
            } else {
                Text("\(store.count) 个文件")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.primary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
