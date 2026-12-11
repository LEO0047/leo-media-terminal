import SwiftUI

struct HistoryView: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @State private var confirmClear = false

    private var groups: [(Date, [HistoryEntry])] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let calendar = Calendar.current
        var result: [(Date, [HistoryEntry])] = []
        for entry in state.downloads.history where term.isEmpty
            || [entry.title, entry.url, entry.uploader].contains(where: { $0.localizedCaseInsensitiveContains(term) }) {
            let day = calendar.startOfDay(for: entry.date)
            if result.last?.0 == day {
                result[result.count - 1].1.append(entry)
            } else {
                result.append((day, [entry]))
            }
        }
        return result
    }

    var body: some View {
        let visibleGroups = groups
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                SectionTitle(title: "歷史紀錄", count: state.downloads.history.count)
                Spacer()
                search
                TerminalButton(title: "清除紀錄…", symbol: "trash") { confirmClear = true }
                    .disabled(state.downloads.history.isEmpty)
                    .confirmationDialog("清除下載歷史紀錄？", isPresented: $confirmClear) {
                        Button("清除紀錄", role: .destructive) { state.downloads.clearHistory() }
                    } message: {
                        Text("已下載的檔案會保留在磁碟上。")
                    }
            }

            if let error = state.downloads.historyError {
                Text(error).terminalFont(13).foregroundStyle(p.red).textSelection(.enabled)
            }
            AppScroll {
                if visibleGroups.isEmpty {
                    TerminalSection(title: "已完成的下載") {
                        EmptyState(title: state.downloads.history.isEmpty ? "還沒有下載紀錄" : "沒有符合的紀錄",
                                   text: state.downloads.history.isEmpty ? "下載完成後，這裡會顯示檔案位置與來源。"
                                    : "可以用檔名、網址或作者搜尋。")
                    }
                } else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(visibleGroups, id: \.0) { day, entries in
                            Section {
                                ForEach(entries) { entry in
                                    TerminalRule()
                                    HistoryRow(entry: entry)
                                }
                            } header: {
                                SectionHeader(title: Fmt.day(day), detail: "\(entries.count) 筆")
                                    .padding(.top, day == visibleGroups.first?.0 ? 0 : 12)
                            }
                        }
                    }
                    .padding(.bottom, 2)
                }
            }
        }
        .onAppear {
            state.downloads.refreshHistory()
            state.downloads.reconcileHistory()
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: DownloadManager.historyChanged,
                                                                      object: state.engine.supportDir.path as NSString)) { _ in
            state.downloads.refreshHistory()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.downloads.refreshHistory()
        }
    }

    private var search: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(p.text3).accessibilityHidden(true)
            TextField("搜尋紀錄", text: $query, prompt: Text("檔名、網址或作者").foregroundStyle(p.text3))
                .labelsHidden().textFieldStyle(.plain).terminalFont(13).focused($searchFocused)
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark").padding(4) }
                    .buttonStyle(.plain).accessibilityLabel("清除搜尋")
            }
        }
        .terminalField(active: searchFocused)
        .frame(width: 225)
    }
}

private struct HistoryRow: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    let entry: HistoryEntry
    @State private var hovered = false

    private var isFile: Bool { entry.qualityLabel == "檔案" }

    private var previewSymbol: String {
        if entry.format.isAudio { return "music.note" }
        if isFile, let path = entry.filePath, !LocalMediaPreviewRequest.isVideoCandidate(path) { return "doc" }
        return "play.rectangle"
    }

    var body: some View {
        let fileExists = entry.filePath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        HStack(spacing: 12) {
            MediaArtwork(title: entry.title, sourceURL: entry.thumbnail, duration: entry.duration,
                         completedPath: entry.filePath,
                         symbol: previewSymbol)
            VStack(alignment: .leading, spacing: 5) {
                Text(entry.title).terminalFont(15, weight: .semibold).foregroundStyle(p.text)
                    .lineLimit(2).help(entry.title)
                MetaLine(parts: [entry.qualityLabel, isFile || entry.format.isAudio ? nil : entry.format.title, entry.fileSize.map(Fmt.bytes),
                                 (entry.thumbnail == nil && entry.filePath == nil) ? entry.duration.map(Fmt.duration) : nil],
                         site: Fmt.site("", url: entry.url))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !fileExists {
                TerminalStatus(title: "找不到檔案", color: p.amber)
            }
            Text(Fmt.time(entry.date)).terminalMetric(11).foregroundStyle(p.text2)
            if fileExists {
                TerminalIconButton(symbol: "play.fill", title: "開啟檔案") { AppState.open(entry.filePath) }
                TerminalIconButton(symbol: "folder", title: "在 Finder 顯示") { AppState.reveal(entry.filePath) }
            }
            Menu {
                if fileExists {
                    Button("開啟檔案") { AppState.open(entry.filePath) }
                    Button("在 Finder 顯示") { AppState.reveal(entry.filePath) }
                    Divider()
                }
                Button("重新下載…") { state.redownload(entry) }
                Button("複製連結") { AppState.copy(entry.url) }
                Divider()
                Button("從歷史紀錄移除") { state.downloads.removeHistory(entry.id) }
            } label: {
                Image(systemName: "ellipsis").terminalFont(14, weight: .semibold)
                    .foregroundStyle(p.text2).frame(width: 22, height: 28)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("更多紀錄操作")
            .help("更多紀錄操作")
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
        .background(hovered ? p.raised : p.panel)
        .onHover { hovered = $0 }
        .onTapGesture(count: 2) { if fileExists { AppState.open(entry.filePath) } }
    }
}
