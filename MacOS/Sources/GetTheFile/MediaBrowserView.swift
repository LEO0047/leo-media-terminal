import SwiftUI
import WebKit

@MainActor
final class MediaPage: NSObject, ObservableObject, WKNavigationDelegate {
    let webView: WKWebView
    @Published var address: String
    @Published var sources: [URL] = []
    @Published var unconfirmed: [URL] = []
    private(set) var covers: [String: String] = [:]
    @Published var message = "開啟播放頁後，選擇要下載的影片。"
    @Published var loading = false
    weak var recorder: PlayerRecording?
    private var revision = UUID()

    init(address: String, recordOnOpen: Bool) {
        self.address = address
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let mute = """
        (() => {
            let muted = true;
            const seen = new WeakSet();
            function setDefaults() {
                for (const item of document.querySelectorAll("video,audio")) {
                    if (!seen.has(item)) { seen.add(item); item.defaultMuted = muted; item.muted = muted; }
                }
            }
            globalThis.leoSetPageMonitor = value => {
                muted = value;
                for (const item of document.querySelectorAll("video,audio")) item.muted = value;
            };
            new MutationObserver(setDefaults).observe(document, {childList:true, subtree:true});
            setDefaults();
        })();
        """
        configuration.userContentController.addUserScript(WKUserScript(source: mute, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient))
        configuration.preferences.inactiveSchedulingPolicy = .none
        configuration.mediaTypesRequiringUserActionForPlayback = recordOnOpen ? [] : .all
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.navigationDelegate = self
    }

    nonisolated static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    func open() {
        guard let url = Self.webURL(address) else {
            message = "請輸入完整的 HTTP 或 HTTPS 播放頁網址。"
            return
        }
        webView.load(URLRequest(url: url))
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if recorder?.busy == true, recorder?.waitingForReload != true, action.targetFrame?.isMainFrame != false {
            decisionHandler(.cancel)
            return
        }
        let url = action.request.url
        let allowed = url.flatMap { Self.webURL($0.absoluteString) } != nil
        let blankFrame = action.targetFrame?.isMainFrame == false && url?.scheme == "about"
        decisionHandler(allowed || blankFrame ? .allow : .cancel)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        recorder?.didStartReload()
        revision = UUID()
        sources = []
        unconfirmed = []
        covers = [:]
        loading = true
        message = "正在載入播放頁…"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        address = webView.url?.absoluteString ?? address
        if let title = webView.title, !title.isEmpty { webView.window?.title = title }
        scan()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!,
                 withError error: Error) { failed(error) }

    private func failed(_ error: Error) {
        if (error as NSError).code == NSURLErrorCancelled { return }
        revision = UUID()
        sources = []
        unconfirmed = []
        covers = [:]
        loading = false
        if recorder?.isBatch == true || recorder?.backgroundOnly == true {
            let ns = error as NSError
            let transient = ns.domain == NSURLErrorDomain && [
                NSURLErrorTimedOut, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed
            ].contains(ns.code)
            recorder?.interrupt((transient ? "連線暫時失敗 · " : "") + ns.localizedDescription)
        }
        message = "無法開啟播放頁。\(error.localizedDescription)"
    }

    func scan() {
        guard !loading, webView.url != nil else { return }
        guard let path = Bundle.main.url(forResource: "media-sources", withExtension: "js"),
              let script = try? String(contentsOf: path, encoding: .utf8) else {
            message = "安裝包缺少媒體辨識元件。"
            return
        }
        let token = UUID()
        revision = token
        webView.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
            guard let self, self.revision == token else { return }
            guard case .success(let value) = result, let data = value as? [String: Any],
                  let list = data["candidates"] as? [String] else {
                self.sources = []
                self.unconfirmed = []
                self.message = "此頁無法讀取媒體清單。"
                return
            }
            func mediaURLs(_ list: [String]) -> [URL] {
                list.compactMap(Self.webURL).filter {
                    ["mp4", "m3u8"].contains($0.pathExtension.lowercased())
                }
            }
            self.covers = (data["covers"] as? [String: String] ?? [:]).compactMapValues { SourcePoster.address($0) }
            self.recorder?.setPagePoster(SourcePoster.address(data["poster"] as? String))
            self.sources = mediaURLs(list)
            self.unconfirmed = mediaURLs(data["unconfirmed"] as? [String] ?? [])
            if !self.sources.isEmpty {
                self.message = "播放器提供了 \(self.sources.count) 個來源。"
            } else if !self.unconfirmed.isEmpty {
                self.message = "頁面載入了媒體，尚未確認哪一個屬於主影片。"
            } else {
                self.message = "尚未找到 MP4 或 HLS。可先播放影片，再按「重新偵測」。"
            }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        recorder?.interrupt("播放頁程序已結束。")
    }

    func close() {
        recorder?.interrupt("播放頁已關閉。")
        revision = UUID()
        webView.navigationDelegate = nil
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: {})
    }
}

private struct PageCanvas: NSViewRepresentable {
    let view: WKWebView
    func makeNSView(context: Context) -> WKWebView { view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

/// Retain each playback window and its recorder until that window really closes.
@MainActor
final class MediaWindows: NSObject, NSWindowDelegate {
    private var sessions: [NSWindow: (page: MediaPage, recorder: PlayerRecording)] = [:]

    var busyCount: Int { sessions.values.filter { $0.recorder.busy }.count }

    @discardableResult
    func open(state: AppState, address: String = "", recordOnOpen: Bool = false, background: Bool = false, configure: ((PlayerRecording, NSWindow) -> Void)? = nil) -> NSWindow {
        let page = MediaPage(address: address, recordOnOpen: recordOnOpen)
        let recorder = PlayerRecording()
        page.recorder = recorder
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 840, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = "媒體終端 · 播放頁"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.delegate = self
        configure?(recorder, window)
        sessions[window] = (page, recorder)
        if background {
            recorder.backgroundOnly = true
            window.isExcludedFromWindowsMenu = true
            window.contentView = page.webView
            if let url = MediaPage.webURL(address) {
                Task { await recorder.start(in: page.webView, state: state, muted: true, initialURL: url) }
            } else {
                Task { recorder.batchEnded?(nil, 0, "播放頁網址無效。") }
            }
            return window
        }
        let content = MediaBrowserView(page: page, recorder: recorder, recordOnOpen: recordOnOpen,
                                       close: { [weak window] in window?.performClose(nil) })
        window.contentView = NSHostingView(rootView: content.environment(state))
        window.contentMinSize = NSSize(width: 720, height: 450)
        window.center()
        if let key = NSApp.keyWindow {
            _ = window.cascadeTopLeft(from: NSPoint(x: key.frame.minX, y: key.frame.maxY))
        }
        if configure == nil { window.makeKeyAndOrderFront(nil) } else { window.orderBack(nil) }
        return window
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sessions[sender]?.recorder.busy != true
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        sessions.removeValue(forKey: window)?.page.close()
    }
}

private struct MediaBrowserView: View {
    @Environment(AppState.self) private var state
    @ObservedObject var page: MediaPage
    @ObservedObject var recorder: PlayerRecording
    let recordOnOpen: Bool
    let close: () -> Void
    @State private var showOtherSources = false
    @State private var listenToPlayer = false
    @State private var launched = false

    @Environment(\.colorScheme) private var systemScheme
    private var scheme: ColorScheme {
        switch state.settings.theme {
        case .system: return systemScheme
        case .dark: return .dark
        case .light: return .light
        }
    }
    private var colors: Palette { scheme == .dark ? .dark : .light }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Text("PLAYER").font(.system(size: 22, weight: .heavy).width(.condensed))
                Text("播放頁").terminalFont(15, weight: .semibold)
                Spacer()
                Button("新增播放頁") { state.mediaWindows.open(state: state) }
                Button("關閉") { close() }.keyboardShortcut(.cancelAction).disabled(recorder.busy)
            }
            .padding(.bottom, 8)
            .overlay(alignment: .bottom) { Rectangle().fill(colors.frame).frame(height: 2) }
            HStack(spacing: 8) {
                Image(systemName: "chevron.right").foregroundStyle(colors.red).accessibilityHidden(true)
                TextField("播放頁網址", text: $page.address)
                    .textFieldStyle(.plain).terminalFont(13, design: .monospaced).onSubmit { page.open() }
                Button("開啟頁面") { page.open() }.disabled(page.address.isEmpty)
            }
            .padding(8).background(colors.field).border(colors.strokeStrong)
            .disabled(recorder.busy)
            ZStack {
                PageCanvas(view: page.webView)
                if page.webView.url == nil && !page.loading {
                    colors.panel
                    Image(systemName: "play.rectangle").font(.system(size: 36, weight: .light))
                        .foregroundStyle(colors.text3).accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .border(colors.stroke)
            HStack {
                Text(page.message).terminalFont(13).foregroundStyle(colors.text2)
                Spacer()
                Button("重新偵測") { page.scan() }.disabled(page.loading || page.webView.url == nil)
            }
            HStack {
                if recorder.busy {
                    Button("停止並儲存片段") { Task { await recorder.stop() } }
                } else {
                    Button("從片頭錄製") {
                        Task { await recorder.start(in: page.webView, state: state, muted: !listenToPlayer) }
                    }.disabled(page.webView.url == nil)
                }
                Toggle("試聽", isOn: $listenToPlayer)
                    .toggleStyle(.checkbox)
                    .onChange(of: listenToPlayer) { _, listen in
                        Task {
                            if recorder.busy { await recorder.setMonitor(muted: !listen) }
                            else {
                                _ = try? await page.webView.callAsyncJavaScript("globalThis.leoSetPageMonitor?.(muted); return true;",
                                    arguments: ["muted": !listen], in: nil, contentWorld: .defaultClient)
                            }
                        }
                    }
                Text(recorder.status).terminalFont(13).lineLimit(3)
                if let saved = recorder.saved {
                    Button("顯示錄製檔") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                }
            }
            if !page.unconfirmed.isEmpty && !recorder.busy {
                Toggle("顯示未確認的來源（\(page.unconfirmed.count)，可能包含廣告）", isOn: $showOtherSources)
                    .toggleStyle(.checkbox)
            }
            let visibleSources = page.sources + (showOtherSources ? page.unconfirmed : [])
            if !visibleSources.isEmpty && !recorder.busy {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(visibleSources, id: \.self) { url in
                            HStack {
                                Text(page.sources.contains(url) ? url.pathExtension.uppercased() : "未確認 · " + url.pathExtension.uppercased()).terminalMetric(12)
                                Text((url.host ?? "") + url.path).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button("加入下載") {
                                    let title = page.webView.title?.trimmingCharacters(in: .whitespacesAndNewlines)
                                    state.enqueueBrowserMedia(url, title: title.flatMap { $0.isEmpty ? nil : $0 } ?? url.deletingPathExtension().lastPathComponent, thumbnail: page.covers[url.absoluteString])
                                    close()
                                }
                            }
                        }
                    }
                }
                .frame(height: min(112, CGFloat(visibleSources.count) * 34))
            }
        }
        .padding(16)
        .foregroundStyle(colors.text)
        .background(colors.background)
        .buttonStyle(TerminalButtonStyle(height: 28))
        .terminalFont(13)
        .environment(\.interfaceTextSize, state.settings.interfaceTextSize)
        .environment(\.palette, colors)
        .preferredColorScheme(state.settings.theme == .system ? nil : scheme)
        .frame(minWidth: 720, idealWidth: 840, minHeight: 450, idealHeight: 600)
        .task {
            guard !launched, page.webView.url == nil, let url = MediaPage.webURL(page.address) else { return }
            launched = true
            if recordOnOpen {
                await recorder.start(in: page.webView, state: state, muted: true, initialURL: url)
            } else { page.open() }
        }
        .onChange(of: page.loading) { _, loading in if loading { showOtherSources = false } }
    }
}
