import SwiftUI

struct HomeView: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        AppScroll {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        SectionTitle(title: "擷取媒體")
                        Spacer()
                        TerminalButton(title: "開啟播放頁", symbol: "play.rectangle") {
                            state.mediaWindows.open(state: state, address: state.urlText)
                        }
                        .help("在 App 內開啟播放頁（⌘N 可開新頁）")
                    }
                    TerminalSection(title: "來源連結") {
                        CaptureInput().padding(14)
                    }
                }
                if state.isInspecting || state.inspectError != nil || state.video != nil {
                    SourcePreview()
                }
                if !state.downloads.items.isEmpty {
                    WorkSummary()
                }
            }
            .padding(.bottom, 12)
        }
    }
}

private struct CaptureInput: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    @Environment(\.snapshotMode) private var snapshotMode
    @FocusState private var urlFocused: Bool
    @State private var showHeaders = false

    private var hasInput: Bool {
        !state.urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var hasHeadersControl: Bool {
        LinkParser.isHLS(state.urlText) || state.video?.isHLS == true || state.video?.isFile == true
    }

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "link").foregroundStyle(p.text3).accessibilityHidden(true)
                    TextField("來源網址", text: $state.urlText,
                              prompt: Text("貼上影片、播放清單、M3U8 或檔案網址").foregroundStyle(p.text3))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .terminalFont(15, design: .monospaced)
                        .focused($urlFocused)
                        .onSubmit { state.submit(download: false) }
                    if hasInput {
                        Button { state.clearInput() } label: {
                            Image(systemName: "xmark").frame(width: 22, height: 24)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(p.text2)
                        .accessibilityLabel("清除網址")
                        .help("清除網址")
                    }
                    Button { state.pasteFromClipboard() } label: {
                        Image(systemName: "doc.on.clipboard").frame(width: 24, height: 24)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(p.text2)
                    .accessibilityLabel("貼上網址")
                    .help("從剪貼簿貼上（⇧⌘V）")
                }
                .terminalField(active: urlFocused, height: 40)
                TerminalButton(title: "讀取連結", height: 40) { state.submit(download: false) }
                    .disabled(!hasInput || state.isInspecting)
                    .help("取得畫質、格式與檔案資訊（Return）")
                TerminalButton(title: "加入下載", symbol: "arrow.down.to.line", prominent: true, height: 40) {
                    state.submit(download: true)
                }
                .disabled(!hasInput || !state.engine.isReady || state.isInspecting)
            }
            HStack(spacing: 8) {
                let destination = state.settings.downloadDirectory
                Button { state.openDownloadFolder() } label: {
                    Label(destination, systemImage: "folder")
                        .terminalMetric(12).foregroundStyle(p.text2)
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("在 Finder 開啟下載資料夾，" + destination)
                .help("在 Finder 開啟 " + destination)
                Spacer(minLength: 8)
                if hasHeadersControl {
                    Button { showHeaders.toggle() } label: {
                        Label(state.hlsHeaders.isEmpty ? "連線標頭" : "連線標頭已設定", systemImage: "key.horizontal")
                    }
                    .buttonStyle(TerminalButtonStyle(quiet: true, height: 24, horizontalPadding: 4))
                    .popover(isPresented: $showHeaders, arrowEdge: .bottom) {
                        HLSHeadersPopover().environment(state).environment(\.palette, p)
                    }
                }
            }
            .frame(minHeight: 24)
        }
        .onAppear { if !snapshotMode { urlFocused = true } }
    }
}

private struct SourcePreview: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        TerminalSection(title: "來源資訊") {
            if state.isInspecting {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("正在讀取來源…").terminalFont(13).foregroundStyle(p.text2)
                }
                .padding(16)
            } else if let error = state.inspectError {
                VStack(alignment: .leading, spacing: 8) {
                    TerminalStatus(title: "讀取失敗", color: p.red)
                    Text(error)
                        .terminalFont(13)
                        .foregroundStyle(p.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            } else if let video = state.video {
                details(video)
            }
        }
    }

    private func details(_ video: VideoInfo) -> some View {
        HStack(alignment: .top, spacing: 26) {
            HStack(alignment: .top, spacing: 12) {
                if video.thumbnail != nil {
                    Thumbnail(url: video.thumbnail, width: 80, height: 48)
                }
                VStack(alignment: .leading, spacing: 7) {
                    Text(video.title).terminalFont(16, weight: .semibold).foregroundStyle(p.text)
                        .lineLimit(3).help(video.title)
                    MetaLine(parts: [
                        video.isFile ? video.size.map(Fmt.bytes) ?? "大小未知" : video.duration.map(Fmt.duration),
                        video.isFile ? video.mime : video.uploader
                    ], site: video.isHLS ? "M3U8" : Fmt.site(video.extractor, url: video.url))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 10) {
                if video.isFile {
                    FileNameField(prompt: video.title)
                    Text(fileConnection(video))
                        .terminalFont(12).foregroundStyle(video.resumable == true ? p.text2 : p.amber)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    if video.isHLS {
                        FileNameField(prompt: "video")
                        Text(hlsConnection(video))
                            .terminalFont(12).foregroundStyle(p.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    QualityPicker(video: video)
                    FormatPicker(selection: Binding(get: { state.selectedFormat }, set: { state.selectedFormat = $0 }),
                                 formats: video.isHLS ? [.mp4, .mp3, .m4a] : OutputFormat.allCases)
                }
            }
            .frame(width: 300 + 12 * state.settings.interfaceTextSize.extraPoints)
        }
        .padding(14)
    }

    private func hlsConnection(_ video: VideoInfo) -> String {
        if video.isLive { return "直播會儲存目前清單中的片段。" }
        if video.encrypted == true { return "串流使用 AES-128。" }
        return "使用 \(state.settings.threadsPerDownload) 條連線下載片段，暫停後可繼續。"
    }

    private func fileConnection(_ video: VideoInfo) -> String {
        guard video.resumable == true else { return "來源使用單一連線，斷線後可能需要重新下載。" }
        let count = min(video.threads ?? 1, state.settings.threadsPerDownload)
        let connection = count > 1 ? "平行連線 \(count) 條" : "單一連線"
        return "\(connection) · 支援續傳"
    }
}

private struct WorkSummary: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        let items = state.downloads.items
        let pending = Array(items.lazy.filter { $0.status != .done }.prefix(3))
        let displayed = pending.isEmpty ? Array(items.prefix(3)) : pending
        TerminalSection(title: pending.isEmpty ? "近期下載" : "待處理下載") {
            ForEach(displayed) { item in
                HStack(spacing: 14) {
                    Text(item.title).terminalFont(14, weight: .medium).foregroundStyle(p.text)
                        .lineLimit(2).help(item.title)
                    Spacer(minLength: 8)
                    if item.status == .running {
                        Text(item.progress.formatted(.percent.precision(.fractionLength(0))))
                            .terminalMetric(12).foregroundStyle(p.text2)
                    }
                    StatusLabel(item: item).fixedSize()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                TerminalRule()
            }
            Button { state.page = .downloads } label: { Label("查看佇列", systemImage: "arrow.right") }
                .buttonStyle(TerminalButtonStyle(height: 29))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
        }
    }
}

private struct FileNameField: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    @FocusState private var focused: Bool
    let prompt: String

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 6) {
            Text("檔名").terminalFont(12, weight: .medium).foregroundStyle(p.text2)
                .accessibilityHidden(true)
            TextField("檔名", text: $state.videoName, prompt: Text(prompt).foregroundStyle(p.text3))
                .labelsHidden()
                .textFieldStyle(.plain)
                .terminalFont(13)
                .focused($focused)
                .terminalField(active: focused)
        }
    }
}

private struct QualityPicker: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    let video: VideoInfo

    var body: some View {
        @Bindable var state = state
        HStack(spacing: 10) {
            Text(state.selectedFormat.isAudio && !video.isHLS ? "音質" : "畫質")
                .terminalFont(12, weight: .medium).foregroundStyle(p.text2)
            Spacer(minLength: 4)
            if state.selectedFormat.isAudio && !video.isHLS {
                let estimated = video.audioSize.map { " · 約 \(Fmt.bytes($0))" } ?? ""
                Text("\(state.settings.audioBitrate) kbps\(estimated)")
                    .terminalMetric().foregroundStyle(p.text)
            } else if video.qualities.isEmpty {
                Text("最高可用畫質").terminalFont(13).foregroundStyle(p.text)
            } else {
                Picker("畫質", selection: $state.selectedQualityID) {
                    ForEach(video.qualities) { quality in
                        Text(qualityTitle(quality)).tag(quality.id)
                    }
                }
                .labelsHidden()
                .controlSize(state.settings.interfaceTextSize == .standard ? .regular : .large)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(minHeight: 25)
    }

    private func qualityTitle(_ quality: Quality) -> String {
        let fps = quality.fps.flatMap { $0 > 30 ? " · \(Int($0)) fps" : nil } ?? ""
        let size = quality.size.map { " · 約 \(Fmt.bytes($0))" } ?? ""
        return quality.label + fps + size
    }
}

struct FormatPicker: View {
    @Environment(\.palette) private var p
    @Binding var selection: OutputFormat
    var formats: [OutputFormat] = OutputFormat.allCases

    var body: some View {
        HStack(spacing: 6) {
            Text("格式").terminalFont(12, weight: .medium).foregroundStyle(p.text2)
            Spacer(minLength: 4)
            ForEach(formats) { format in
                Button { selection = format } label: {
                    Text(format.title).terminalMetric(11).fixedSize()
                }
                .buttonStyle(TerminalButtonStyle(selected: selection == format, height: 28, horizontalPadding: 8))
                .accessibilityAddTraits(selection == format ? [.isSelected] : [])
                .help(format.caption)
            }
        }
    }
}

private struct HLSHeadersPopover: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "連線標頭")
            VStack(alignment: .leading, spacing: 10) {
                field("Referer（播放頁網址）", text: $state.hlsHeaders.referer, example: "https://example.com/watch")
                SecureField("Cookie", text: $state.hlsHeaders.cookies, prompt: Text("Cookie").foregroundStyle(p.text3))
                    .textFieldStyle(.plain).terminalField()
                field("相對路徑的基底網址", text: $state.hlsHeaders.baseURL, example: "https://example.com/video/")
                HStack {
                    TerminalButton(title: "重設") { state.hlsHeaders = HLSHeaders() }
                    Spacer()
                    TerminalButton(title: "套用並讀取", prominent: true) {
                        dismiss()
                        state.reinspect()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding([.horizontal, .bottom], 14)
        }
        .foregroundStyle(p.text)
        .background(p.panel)
        .frame(width: 400)
    }

    private func field(_ title: String, text: Binding<String>, example: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).terminalFont(12).foregroundStyle(p.text2).accessibilityHidden(true)
            TextField(title, text: text, prompt: Text(example).foregroundStyle(p.text3))
                .labelsHidden().textFieldStyle(.plain).terminalField()
        }
    }
}
