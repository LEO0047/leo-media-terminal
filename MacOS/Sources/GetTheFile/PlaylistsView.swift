import SwiftUI

struct PlaylistsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                SectionTitle(title: "網址清單")
                Spacer()
                TerminalButton(title: "匯入網址清單…", symbol: "doc.badge.plus", prominent: state.batch == nil) {
                    state.inspectError = nil
                    state.chooseLinksFile()
                }
                .help("匯入 TXT、Markdown 或 M3U8 清單（⌘O）")
            }
            if let error = state.inspectError, error.hasPrefix("清單沒有網址") {
                Text(error).terminalFont(13).foregroundStyle(p.red).textSelection(.enabled)
            }

            HStack(alignment: .top, spacing: 16) {
                if let batch = state.batch {
                    BatchList(batch: batch).id(batch.id)
                } else {
                    TerminalSection(title: "清單內容") {
                        VStack(alignment: .leading, spacing: 0) {
                            EmptyState(title: "尚未匯入網址清單",
                                       text: "匯入 TXT、Markdown 或 M3U8，或到擷取頁貼上多個網址與播放清單。")
                            TerminalButton(title: "前往擷取", symbol: "arrow.right") { state.page = .home }
                                .padding([.horizontal, .bottom], 16)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                AppScroll {
                    VStack(alignment: .leading, spacing: 14) {
                        if let batch = state.batch { BatchOptions(batch: batch) }
                        RecordingBatchPanel()
                    }
                    .padding(.bottom, 1)
                }
                .frame(width: 285 + 10 * state.settings.interfaceTextSize.extraPoints)
            }
        }
    }
}

private struct BatchList: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    @FocusState private var rangeFocused: Bool
    let batch: Batch
    @State private var rangeText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "清單內容", detail: "已選 \(state.batchSelection.count)／\(batch.entries.count)")
            TerminalRule()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(batch.title).terminalFont(15, weight: .semibold).foregroundStyle(p.text)
                            .lineLimit(2).help(batch.title)
                        MetaLine(parts: [batch.uploader, totalDuration], site: sourceLabel)
                    }
                    Spacer(minLength: 0)
                    TerminalIconButton(symbol: "xmark", title: "關閉目前清單") { state.closeBatch() }
                }
                HStack(spacing: 6) {
                    TerminalButton(title: "全選", height: 29) { state.batchSelection = Set(batch.entries.indices) }
                    TerminalButton(title: "取消全選", height: 29) { state.batchSelection = [] }
                    Spacer(minLength: 5)
                    TextField("選取範圍", text: $rangeText,
                              prompt: Text("1,3,5-7").foregroundStyle(p.text3))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .terminalMetric(11)
                        .focused($rangeFocused)
                        .terminalField(active: rangeFocused, height: 29)
                        .frame(maxWidth: 130)
                        .onSubmit { if !rangeText.isEmpty { state.applySelection(rangeText) } }
                    TerminalButton(title: "選取", height: 29) { state.applySelection(rangeText) }
                        .disabled(rangeText.isEmpty)
                }
            }
            .padding(13)
            TerminalRule()

            AppScroll {
                LazyVStack(spacing: 0) {
                    ForEach(Array(batch.entries.enumerated()), id: \.offset) { index, entry in
                        EntryRow(index: index, entry: entry, selection: Binding(
                            get: { state.batchSelection.contains(index) },
                            set: { checked in
                                if checked { state.batchSelection.insert(index) }
                                else { state.batchSelection.remove(index) }
                            }
                        ))
                        if index < batch.entries.count - 1 { TerminalRule() }
                    }
                }
            }
            .frame(maxHeight: .infinity)
        }
        .background(p.panel)
        .overlay { Rectangle().strokeBorder(p.stroke, lineWidth: 1).allowsHitTesting(false) }
    }

    private var sourceLabel: String {
        switch batch.source {
        case .playlist: return "播放清單"
        case .file: return "已匯入檔案"
        case .pasted: return "貼上的網址"
        }
    }

    private var totalDuration: String? {
        let duration = batch.entries.compactMap(\.duration).reduce(0, +)
        return duration > 0 ? Fmt.duration(duration) : nil
    }
}

private struct EntryRow: View {
    @Environment(\.palette) private var p
    let index: Int
    let entry: PlaylistEntry
    @Binding var selection: Bool
    @State private var hovered = false

    var body: some View {
        Toggle(isOn: $selection) {
            HStack(spacing: 9) {
                Text("\(index + 1)")
                    .terminalMetric(11).foregroundStyle(p.text3)
                    .frame(minWidth: 18, alignment: .trailing)
                if entry.thumbnail != nil {
                    Thumbnail(url: entry.thumbnail, width: 51, height: 30)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title).terminalFont(13, weight: .medium).foregroundStyle(p.text)
                        .lineLimit(1).truncationMode(.middle)
                    if let uploader = entry.uploader, !uploader.isEmpty {
                        Text(uploader).terminalFont(11).foregroundStyle(p.text2).lineLimit(1)
                    }
                }
                Spacer(minLength: 5)
                if let duration = entry.duration {
                    Text(Fmt.duration(duration)).terminalMetric(11).foregroundStyle(p.text2)
                }
            }
            .contentShape(Rectangle())
        }
        .toggleStyle(.checkbox)
        .accessibilityLabel("\(index + 1)，\(entry.title)")
        .padding(.horizontal, 12)
        .frame(minHeight: 42)
        .contentShape(Rectangle())
        .background(selection || hovered ? p.raised : p.panel)
        .overlay(alignment: .leading) {
            if selection {
                Rectangle().fill(p.frame).frame(width: 2).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .onHover { hovered = $0 }
        .help(entry.title)
    }
}

private struct BatchOptions: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    let batch: Batch

    var body: some View {
        @Bindable var state = state
        @Bindable var settings = state.settings
        TerminalSection(title: "批次下載設定") {
            VStack(alignment: .leading, spacing: 12) {
                FormatPicker(selection: $state.batchFormat)
                if state.batchFormat.isAudio {
                    HStack {
                        Text("音質").terminalFont(12).foregroundStyle(p.text2)
                        Spacer()
                        Text("\(settings.audioBitrate) kbps").terminalMetric().foregroundStyle(p.text)
                    }
                } else {
                    Picker("最高畫質", selection: $state.batchHeight) {
                        ForEach(AppSettings.heightOptions, id: \.0) { height, title in Text(title).tag(height) }
                    }
                    Text("指定畫質不可用時，會下載可用的較低畫質。")
                        .terminalFont(12).foregroundStyle(p.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if batch.isPlaylist {
                    Toggle("各播放清單存入子資料夾", isOn: $settings.playlistSubfolder).toggleStyle(.checkbox)
                }

                let destination = batch.isPlaylist && settings.playlistSubfolder
                    ? (settings.downloadDirectory as NSString).appendingPathComponent(LinkParser.folderName(batch.title))
                    : settings.downloadDirectory
                Label {
                    Text(destination).lineLimit(2).truncationMode(.middle)
                } icon: {
                    Image(systemName: "folder")
                }
                .terminalFont(11, design: .monospaced).foregroundStyle(p.text3)
                .help(destination)

                TerminalButton(title: "下載所選項目（\(state.batchSelection.count)）", symbol: "arrow.down.to.line",
                               prominent: true, height: 36, fullWidth: true) { state.downloadBatch() }
                    .disabled(state.batchSelection.isEmpty || !state.engine.isReady)
            }
            .terminalFont(12)
            .foregroundStyle(p.text)
            .padding(13)
        }
    }
}

private struct RecordingBatchPanel: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        let recording = state.recordingBatch
        TerminalSection(title: "CSV 批次錄製") {
            VStack(alignment: .leading, spacing: 9) {
                Text(recording.status).terminalFont(13).foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
                if !recording.running {
                    Text("選擇原 CSV 與逐行對應的網址清單，錄製待處理項目。")
                        .terminalFont(12).foregroundStyle(p.text2)
                        .fixedSize(horizontal: false, vertical: true)
                    TerminalButton(title: "選擇 CSV…", symbol: "tablecells") { recording.choose(state) }
                        .disabled(!state.engine.isReady)
                } else {
                    TerminalButton(title: recording.paused ? "繼續補位" : "暫停補位",
                                   symbol: recording.paused ? "play" : "pause") { recording.paused.toggle() }
                }
                if recording.running || recording.status != "尚未啟動批次錄製" {
                    TerminalButton(title: "查看逐筆進度", symbol: "list.bullet") { recording.showProgress() }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(13)
        }
    }
}
