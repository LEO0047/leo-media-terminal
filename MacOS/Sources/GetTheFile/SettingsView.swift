import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p
    @State private var confirmReinstall = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionTitle(title: "設定")
            GeometryReader { geometry in
                AppScroll {
                    if geometry.size.width >= 960 {
                        HStack(alignment: .top, spacing: 14) {
                            VStack(spacing: 14) {
                                downloadSettings
                                qualitySettings
                            }
                                .frame(maxWidth: .infinity)
                            VStack(spacing: 14) {
                                appearanceSettings
                                engineSettings
                                aboutSection
                            }
                                .frame(maxWidth: .infinity)
                        }
                        .padding(.bottom, 4)
                    } else {
                        VStack(spacing: 14) {
                            appearanceSettings
                            downloadSettings
                            qualitySettings
                            engineSettings
                            aboutSection
                        }
                        .frame(maxWidth: 820)
                        .padding(.bottom, 4)
                    }
                }
            }
        }
    }

    private var downloadSettings: some View {
        @Bindable var settings = state.settings
        return TerminalSection(title: "下載與儲存") {
            settingRow("下載資料夾", detail: settings.downloadDirectory) {
                TerminalButton(title: "在 Finder 開啟", symbol: "folder", height: 29) { state.openDownloadFolder() }
                TerminalButton(title: "變更…", height: 29) { state.chooseDownloadFolder() }
            }
            TerminalRule()
            settingRow("播放清單子資料夾", detail: "將每份播放清單分開儲存。") {
                Toggle("播放清單子資料夾", isOn: $settings.playlistSubfolder).toggleStyle(.switch).labelsHidden()
            }
            TerminalRule()
            settingRow("同時下載數", detail: "一般下載及下次啟動的背景錄製批次，各自最多同時處理這個數量。") {
                Stepper(value: $settings.maxConcurrent, in: 1...5) {
                    Text("\(settings.maxConcurrent)").terminalMetric(13)
                        .foregroundStyle(p.text).frame(width: 22)
                }
                .accessibilityLabel("同時下載數")
                .accessibilityValue("\(settings.maxConcurrent)")
                .onChange(of: settings.maxConcurrent) { _, _ in state.downloads.schedule() }
            }
            TerminalRule()
            settingRow("每筆下載的連線數", detail: "適用於支援分段的來源，自下一筆下載起生效。") {
                Stepper(value: $settings.threadsPerDownload, in: 1...16) {
                    Text("\(settings.threadsPerDownload)").terminalMetric(13)
                        .foregroundStyle(p.text).frame(width: 22)
                }
                .accessibilityLabel("每筆下載的連線數")
                .accessibilityValue("\(settings.threadsPerDownload)")
            }
            TerminalRule()
            settingRow("下載完成通知", detail: "App 在背景時，送出通知。") {
                Toggle("下載完成通知", isOn: $settings.notifyOnFinish).toggleStyle(.switch).labelsHidden()
            }
        }
    }

    private var qualitySettings: some View {
        @Bindable var settings = state.settings
        return TerminalSection(title: "畫質與格式") {
            settingRow("預設畫質", detail: nil) {
                Picker("預設畫質", selection: $settings.defaultHeight) {
                    ForEach(AppSettings.heightOptions, id: \.0) { Text($0.1).tag($0.0) }
                }
                .labelsHidden().frame(width: 162)
            }
            TerminalRule()
            settingRow("預設格式", detail: nil) {
                Picker("預設格式", selection: $settings.defaultFormat) {
                    ForEach(OutputFormat.allCases) { Text($0.title).tag($0) }
                }
                .labelsHidden().frame(width: 96)
            }
            TerminalRule()
            settingRow("MP3／M4A 位元率", detail: nil) {
                Picker("MP3／M4A 位元率", selection: $settings.audioBitrate) {
                    ForEach([128, 192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                }
                .labelsHidden().frame(width: 100)
            }
            TerminalRule()
            settingRow("QuickTime 相容性", detail: "同解析度有 H.264 與 AAC 時優先使用。") {
                Toggle("QuickTime 相容性", isOn: $settings.quickTimeCompatible).toggleStyle(.switch).labelsHidden()
            }
        }
    }

    private var appearanceSettings: some View {
        @Bindable var settings = state.settings
        return TerminalSection(title: "外觀") {
            settingRow("介面字級", detail: nil) {
                choices(InterfaceTextSize.allCases, selection: $settings.interfaceTextSize, title: \.title)
            }
            TerminalRule()
            settingRow("主題", detail: nil) {
                choices(ThemeMode.allCases, selection: $settings.theme, title: \.title)
            }
        }
    }

    private func choices<Option: Identifiable & Equatable>(
        _ options: [Option], selection: Binding<Option>, title: KeyPath<Option, String>
    ) -> some View {
        HStack(spacing: 3) {
            ForEach(options) { option in
                let selected = selection.wrappedValue == option
                Button(option[keyPath: title]) { selection.wrappedValue = option }
                    .buttonStyle(TerminalButtonStyle(selected: selected, height: 30, horizontalPadding: 8))
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
    }

    private var engineSettings: some View {
        @Bindable var settings = state.settings
        let engine = state.engine
        return TerminalSection(title: "下載環境") {
            settingRow("yt-dlp", detail: engine.updateMessage ?? engineStatus) {
                TerminalButton(title: engine.isUpdating ? "更新中…" : "更新", symbol: "arrow.clockwise", height: 29) {
                    Task { await engine.update() }
                }
                .disabled(!engine.isReady || engine.isUpdating || state.downloads.runningCount > 0)
            }
            TerminalRule()
            settingRow("自動更新 yt-dlp", detail: "啟動時檢查，兩次檢查至少間隔 12 小時。") {
                Toggle("自動更新 yt-dlp", isOn: $settings.autoUpdateEngine).toggleStyle(.switch).labelsHidden()
            }
            TerminalRule()
            settingRow("Python", detail: engine.pythonVersion.map { "\($0) · App 專用環境" } ?? "未取得版本") {
                EmptyView()
            }
            TerminalRule()
            settingRow("ffmpeg", detail: engine.ffmpegPath ?? "缺少 ffmpeg，部分影音無法合併或驗證。") {
                if engine.ffmpegPath != nil { TerminalStatus(title: "已就緒", color: p.green) }
            }
            TerminalRule()
            settingRow("YouTube JavaScript 引擎", detail: engine.denoPath ?? "缺少 Deno 或 Node，部分格式可能無法讀取。") {
                if engine.denoPath != nil { TerminalStatus(title: "已就緒", color: p.green) }
            }
            TerminalRule()
            settingRow("下載環境檢查", detail: "查看必要元件的安裝進度與錯誤。") {
                TerminalButton(title: "檢查…", height: 29) { state.showSetup = true }
            }
            TerminalRule()
            settingRow("工具資料夾", detail: engine.supportDir.path) {
                TerminalButton(title: "顯示", height: 29) { NSWorkspace.shared.open(engine.supportDir) }
                TerminalButton(title: "重新安裝…", height: 29) { confirmReinstall = true }
                    .disabled(state.downloads.runningCount > 0)
                    .confirmationDialog("重新安裝 yt-dlp 環境？", isPresented: $confirmReinstall) {
                        Button("重新安裝") { Task { await engine.install() } }
                    } message: {
                        Text("App 會重新建立 yt-dlp 環境，並保留下載佇列與歷史紀錄。")
                    }
            }
        }
    }

    private var aboutSection: some View {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        return TerminalSection(title: "關於") {
            settingRow("媒體終端" + (version.map { " \($0)" } ?? ""), detail: "以 GetTheFile 為基礎。") {
                TerminalButton(title: "支援的網站", height: 29) {
                    if let url = URL(string: "https://github.com/yt-dlp/yt-dlp/blob/master/supportedsites.md") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }
    }

    private var engineStatus: String {
        switch state.engine.status {
        case .ready: return state.engine.ytdlpVersion.map { "版本 \($0)" } ?? "已就緒"
        case .checking: return "檢查中…"
        case .needsSetup: return "缺少必要元件"
        case .installing(let message), .failed(let message): return message
        }
    }

    private func settingRow<T: View>(_ title: String, detail: String?, @ViewBuilder controls: () -> T) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).terminalFont(13, weight: .medium).foregroundStyle(p.text)
                if let detail {
                    Text(detail)
                        .terminalFont(12)
                        .foregroundStyle(p.text2)
                        .fixedSize(horizontal: false, vertical: true)
                        .help(detail)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6, content: controls)
                .terminalFont(13)
                .controlSize(state.settings.interfaceTextSize == .standard ? .regular : .large)
                .fixedSize(horizontal: true, vertical: true)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 9)
    }
}
