import SwiftUI

struct DownloadsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    @State private var filter = Filter.all

    enum Filter: String, CaseIterable, Identifiable {
        case all = "全部", active = "處理中", done = "已完成", failed = "失敗"
        var id: String { rawValue }

        func includes(_ item: DownloadItem) -> Bool {
            switch self {
            case .all: return true
            case .active: return item.status.isActive || item.status == .paused
            case .done: return item.status == .done
            case .failed: return item.status == .failed
            }
        }
    }

    var body: some View {
        let items = state.downloads.items
        let visible = items.filter(filter.includes)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                SectionTitle(title: "下載佇列", count: visible.count)
                HStack(spacing: 2) {
                    ForEach(Filter.allCases) { option in
                        Button(option.rawValue) { filter = option }
                            .buttonStyle(TerminalButtonStyle(selected: filter == option, quiet: true, height: 30))
                            .accessibilityAddTraits(filter == option ? [.isSelected] : [])
                    }
                }
                Spacer(minLength: 4)
                if !items.isEmpty { queueMenu }
                TerminalButton(title: "在 Finder 開啟", symbol: "folder") { state.openDownloadFolder() }
            }

            AppScroll {
                LiveRecordingPreviews(filterAllowsActive: filter == .all || filter == .active)
                if visible.isEmpty && ((state.livePreviews.isEmpty && state.batchPreviews.isEmpty) || !(filter == .all || filter == .active)) {
                    emptyView(isEmpty: items.isEmpty)
                } else {
                    LazyVStack(spacing: 0) {
                        ForEach(visible) { item in
                            TerminalRule()
                            DownloadRow(item: item)
                        }
                    }
                }
            }
        }
    }

    private var queueMenu: some View {
        let downloads = state.downloads
        return Menu {
            Button("全部暫停") { downloads.pauseAll() }.disabled(downloads.activeCount == 0)
            Button("全部繼續") { downloads.resumeAll() }
                .disabled(!downloads.items.contains { $0.status == .paused })
            Button("移出已完成的項目") { downloads.clearFinished() }
                .disabled(!downloads.items.contains { $0.status == .done })
        } label: {
            Label("管理佇列", systemImage: "slider.horizontal.3")
                .terminalFont(12, weight: .medium)
                .padding(.horizontal, 9).frame(height: 33)
                .background(p.field)
                .overlay { Rectangle().strokeBorder(p.strokeStrong, lineWidth: 1).allowsHitTesting(false) }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }

    private func emptyView(isEmpty: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            EmptyState(title: isEmpty ? "佇列目前是空的" : "沒有符合的下載項目",
                       text: isEmpty ? "到擷取頁貼上來源連結，即可加入下載。" : "切換上方篩選條件查看其他工作。")
            if isEmpty {
                TerminalButton(title: "前往擷取", symbol: "arrow.right") { state.page = .home }
                    .padding([.horizontal, .bottom], 16)
            }
        }
    }
}

struct DownloadRow: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    let item: DownloadItem
    @State private var hovered = false

    private var completedPath: String? { item.status == .done ? item.filePath : nil }
    private var symbol: String {
        if item.format.isAudio { return "music.note" }
        if item.isFile, let completedPath, !LocalMediaPreviewRequest.isVideoCandidate(completedPath) {
            return "doc"
        }
        return "play.rectangle"
    }

    var body: some View {
        HStack(spacing: 12) {
            MediaArtwork(title: item.title, sourceURL: item.thumbnail, duration: item.duration,
                         completedPath: completedPath, symbol: symbol)

            VStack(alignment: .leading, spacing: 5) {
                Text(item.title)
                    .terminalFont(15, weight: .semibold).foregroundStyle(p.text)
                    .lineLimit(2).help(item.title)
                MetaLine(parts: [item.qualityLabel, item.sizeLabel, (item.thumbnail == nil && completedPath == nil) ? item.duration.map(Fmt.duration) : nil, item.playlistTitle],
                         site: Fmt.site(item.extractor, url: item.url))
                if let caption {
                    Text(caption).terminalFont(12)
                        .foregroundStyle(item.status == .failed ? p.red : p.text3)
                        .lineLimit(item.status == .failed ? 3 : 1).help(caption)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 5) {
                StatusLabel(item: item)
                if item.status == .running || item.status == .paused {
                    HStack(spacing: 7) {
                        ProgressBar(value: item.progress, fill: item.status == .paused ? p.amber : p.accent)
                            .accessibilityHidden(true)
                        Text(item.progress.formatted(.percent.precision(.fractionLength(0))))
                            .terminalMetric(11).foregroundStyle(p.text2)
                    }
                }
            }
            .frame(width: 110, alignment: .leading)

            actionButton
            moreMenu
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(hovered ? p.raised : p.panel)
        .onHover { hovered = $0 }
        .contextMenu { menuItems }
        .onTapGesture(count: 2) { if item.status == .done { AppState.open(item.filePath) } }
        .task(id: item.id) { await state.downloads.loadQueuedPoster(for: item.id) }
        .onDisappear { state.downloads.cancelQueuedPoster(for: item.id) }
    }

    private var caption: String? {
        switch item.status {
        case .failed: return item.error
        case .running:
            let parts = [item.stage ?? item.note, item.stage == nil ? item.eta.flatMap { $0 > 0 ? Fmt.eta($0) : nil } : nil]
                .compactMap { $0 }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        case .done:
            return item.filePath.map { ($0 as NSString).lastPathComponent }
        default:
            return nil
        }
    }

    @ViewBuilder private var actionButton: some View {
        switch item.status {
        case .running, .queued:
            TerminalIconButton(symbol: "pause.fill", title: "暫停下載") { state.downloads.pause(item.id) }
        case .paused:
            TerminalIconButton(symbol: "play.fill", title: "繼續下載") { state.downloads.resume(item.id) }
        case .done:
            TerminalIconButton(symbol: "folder", title: "在 Finder 顯示") { AppState.reveal(item.filePath) }
        case .failed:
            TerminalIconButton(symbol: "arrow.clockwise", title: "重試下載") { state.downloads.resume(item.id) }
        }
    }

    private var moreMenu: some View {
        Menu { menuItems } label: {
            Image(systemName: "ellipsis").terminalFont(14, weight: .semibold)
                .foregroundStyle(p.text2).frame(width: 23, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("更多下載操作")
        .help("更多下載操作")
    }

    @ViewBuilder private var menuItems: some View {
        switch item.status {
        case .done:
            Button("開啟檔案") { AppState.open(item.filePath) }
            Button("在 Finder 顯示") { AppState.reveal(item.filePath) }
        case .running, .queued: Button("暫停") { state.downloads.pause(item.id) }
        case .paused: Button("繼續") { state.downloads.resume(item.id) }
        case .failed: Button("重試") { state.downloads.resume(item.id) }
        }
        Divider()
        Button("複製連結") { AppState.copy(item.url) }
        if item.url.hasPrefix("http"), !item.isHLS, !item.isFile {
            Button("在瀏覽器開啟") { if let url = URL(string: item.url) { NSWorkspace.shared.open(url) } }
        }
        Divider()
        if item.status == .done || item.status == .failed || item.status == .paused {
            Button("移出佇列") { state.downloads.remove(item.id) }
        }
        if item.status != .done {
            Button("取消並刪除暫存", role: .destructive) { state.downloads.cancel(item.id) }
        }
    }
}

struct StatusLabel: View {
    @Environment(\.palette) private var p
    let item: DownloadItem

    var body: some View {
        switch item.status {
        case .running:
            TerminalStatus(title: item.speed.flatMap { $0 > 0 ? Fmt.speed($0) : nil } ?? "下載中", color: p.accent)
        case .queued:
            TerminalStatus(title: "排隊中", color: p.text2)
        case .paused:
            TerminalStatus(title: "已暫停", color: p.amber)
        case .done:
            TerminalStatus(title: "已完成", color: p.green)
        case .failed:
            TerminalStatus(title: "失敗", color: p.red)
        }
    }
}
