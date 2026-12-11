import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(AppState.self) private var state
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.snapshotMode) private var snapshotMode
    @State private var dropTargeted = false

    private var palette: Palette {
        switch state.settings.theme {
        case .dark: return .dark
        case .light: return .light
        case .system: return systemScheme == .dark ? .dark : .light
        }
    }

    private var preferredScheme: ColorScheme? {
        switch state.settings.theme {
        case .dark: return .dark
        case .light: return .light
        case .system: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TerminalMasthead()
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 14)
        }
        .padding(.top, 29)
        .background(palette.background)
        .ignoresSafeArea()
        .disabled(SetupOverlay.isVisible(for: state))
        .accessibilityHidden(SetupOverlay.isVisible(for: state))
        .overlay { SetupOverlay() }
        .overlay(alignment: .bottom) { ToastView() }
        .overlay {
            if dropTargeted {
                Rectangle()
                    .strokeBorder(palette.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                    .padding(6)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $dropTargeted) { state.handleDrop($0) }
        .terminalFont(13)
        .environment(\.interfaceTextSize, state.settings.interfaceTextSize)
        .environment(\.palette, palette)
        .preferredColorScheme(preferredScheme)
        .tint(palette.accent)
        .onAppear { state.livePreviews = LiveRecordingPreview.list(in: state.engine.supportDir) }
        .onReceive(DistributedNotificationCenter.default().publisher(for: LiveRecordingPreview.changed,
                       object: state.engine.supportDir.path as NSString)) { _ in
            state.livePreviews = LiveRecordingPreview.list(in: state.engine.supportDir)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.livePreviews = LiveRecordingPreview.list(in: state.engine.supportDir)
        }
        .task {
            guard !snapshotMode else { return }
            await state.start()
            if !state.handledLaunchRequests {
                state.handledLaunchRequests = true
                let args = ProcessInfo.processInfo.arguments
                if let i = args.firstIndex(of: "--record-batch"), i + 2 < args.count {
                    let handoff = args.firstIndex(of: "--batch-handoff").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                    state.recordingBatch.start(state, csv: args[i + 1], list: args[i + 2], handoff: handoff,
                                               trial: args.contains("--trial-four"))
                }
                for (flag, address) in zip(args, args.dropFirst()) where flag == "--record" {
                    if let url = MediaPage.webURL(address) {
                        state.mediaWindows.open(state: state, address: url.absoluteString, recordOnOpen: true)
                    }
                }
            }
            await state.receiveBrowserLinks()
        }
    }

    @ViewBuilder private var content: some View {
        switch state.page {
        case .home: HomeView()
        case .downloads: DownloadsView()
        case .playlists: PlaylistsView()
        case .history: HistoryView()
        case .settings: SettingsView()
        }
    }
}

private struct TerminalMasthead: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        HStack(spacing: 18) {
            Text("MEDIA TERMINAL")
                .font(TerminalType.display(24))
                .fixedSize()

            Spacer(minLength: 4)

            ViewThatFits(in: .horizontal) {
                tabs(showSymbols: true)
                tabs(showSymbols: false)
            }

            Spacer(minLength: 4)

            Button {
                state.showSetup = true
            } label: {
                TerminalStatus(title: engineText, color: engineColor)
            }
            .buttonStyle(TerminalButtonStyle(height: 33))
            .help("檢查下載環境")
            .accessibilityHint("開啟下載環境檢查")
            .fixedSize()
        }
        .foregroundStyle(p.text)
        .padding(.horizontal, 20)
        .frame(height: 59)
        .background(p.header)
        .overlay(alignment: .bottom) {
            Rectangle().fill(p.frame).frame(height: 2).accessibilityHidden(true)
        }
    }

    private func tabs(showSymbols: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(Page.allCases) { page in navItem(page, showSymbol: showSymbols) }
        }
        .fixedSize()
    }

    private func navItem(_ page: Page, showSymbol: Bool) -> some View {
        let selected = state.page == page
        return Button {
            state.page = page
        } label: {
            HStack(spacing: 6) {
                if showSymbol { Image(systemName: navSymbol(page)).accessibilityHidden(true) }
                Text(page == .home ? "擷取" : page.title)
                if page == .downloads, state.downloads.activeCount > 0 {
                    Text("\(state.downloads.activeCount)")
                        .terminalMetric(10)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(p.frame)
                        .foregroundStyle(Color(hex: 0xFFF2E3))
                }
            }
            .fixedSize()
        }
        .buttonStyle(TerminalButtonStyle(selected: selected, height: 34))
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private var engineText: String {
        switch state.engine.status {
        case .ready: return state.engine.missingComponents.isEmpty ? "引擎就緒" : "缺少選用元件"
        case .checking: return "檢查中"
        case .needsSetup: return "需要安裝元件"
        case .installing: return "安裝中"
        case .failed: return "引擎發生錯誤"
        }
    }

    private var engineColor: Color {
        switch state.engine.status {
        case .ready: return state.engine.missingComponents.isEmpty ? p.green : p.amber
        case .checking, .installing: return p.text2
        case .needsSetup: return p.amber
        case .failed: return p.red
        }
    }

    private func navSymbol(_ page: Page) -> String {
        switch page {
        case .home: return "arrow.down.to.line"
        case .downloads: return "tray.full"
        case .playlists: return "list.bullet.rectangle"
        case .history: return "clock"
        case .settings: return "gearshape"
        }
    }
}

private struct ToastView: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        if let toast = state.toast {
            HStack(spacing: 12) {
                Text(toast)
                    .terminalFont(13, weight: .medium)
                    .foregroundStyle(p.text)
                    .fixedSize(horizontal: false, vertical: true)
                TerminalIconButton(symbol: "xmark", title: "關閉通知") { state.toast = nil }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(p.panel)
            .overlay { Rectangle().strokeBorder(p.frame, lineWidth: 2).allowsHitTesting(false) }
            .padding(.bottom, 20)
            .frame(maxWidth: 640)
        }
    }
}
