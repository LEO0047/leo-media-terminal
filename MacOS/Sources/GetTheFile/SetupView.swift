import SwiftUI

struct SetupOverlay: View {
    @Environment(AppState.self) private var state

    static func isVisible(for state: AppState) -> Bool {
        switch state.engine.status {
        case .needsSetup, .installing, .failed: return true
        case .ready, .checking: return state.showSetup
        }
    }

    var body: some View {
        if Self.isVisible(for: state) {
            GeometryReader { geo in
                ZStack {
                    Color.black.opacity(0.62).ignoresSafeArea()
                    SetupCard()
                        .frame(width: min(600, geo.size.width - 32))
                        .padding(.vertical, 20)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

private struct SetupCard: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    var body: some View {
        let engine = state.engine
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                Text("下載環境檢查")
                    .terminalFont(18, weight: .semibold)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if engine.status == .ready, !engine.isInstalling {
                    TerminalIconButton(symbol: "xmark", title: "關閉下載環境檢查") { state.finishSetup() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .foregroundStyle(p.text)
            .padding(.horizontal, 15)
            .frame(height: 51)
            .background(p.header)
            .overlay(alignment: .leading) { Rectangle().fill(p.frame).frame(width: 3) }
            TerminalRule()

            ScrollView {
                components
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 292)
            .fixedSize(horizontal: false, vertical: true)

            TerminalRule()
            footer
        }
        .background(p.panel)
        .overlay { Rectangle().strokeBorder(p.frame, lineWidth: 2).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("下載環境檢查")
    }

    private var components: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(summary)
                .terminalFont(13)
                .foregroundStyle(p.text2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 15)
                .padding(.vertical, 11)
            ForEach(state.engine.components) { component in
                TerminalRule()
                ComponentRow(component: component)
            }
        }
    }

    private var summary: String {
        let engine = state.engine
        switch engine.status {
        case .checking: return "正在檢查這台 Mac 的下載元件。"
        case .installing: return "正在安裝下載元件。"
        case .failed(let message): return message
        case .ready where engine.missingComponents.isEmpty: return "下載環境已就緒。"
        default: return "檢查下方清單，安裝缺少的下載元件。"
        }
    }

    private var footer: some View {
        let engine = state.engine
        return HStack(spacing: 7) {
            if engine.isInstalling || engine.status == .checking {
                ProgressView().controlSize(.small)
                Text(engine.isInstalling ? "安裝中…" : "檢查中…").terminalFont(13).foregroundStyle(p.text2)
                Spacer()
            } else {
                TerminalButton(title: "重新檢查", height: 33) { Task { await recheck() } }
                Spacer(minLength: 8)
                if !engine.missingComponents.isEmpty {
                    if !engine.missingRequired {
                        TerminalButton(title: "稍後安裝") { state.finishSetup() }
                    }
                    TerminalButton(title: "安裝元件（約 \(engine.missingDownloadMB) MB）", symbol: "arrow.down.to.line",
                                   prominent: true) { state.installMissing() }
                } else {
                    TerminalButton(title: "顯示工具資料夾", symbol: "folder") {
                        try? FileManager.default.createDirectory(at: engine.supportDir, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(engine.supportDir)
                    }
                    .disabled(!engine.isReady)
                    TerminalButton(title: "完成", prominent: true) { state.finishSetup() }
                        .disabled(!engine.isReady)
                }
            }
        }
        .padding(14)
    }

    private func recheck() async {
        await state.engine.bootstrap(allowUpdate: false)
        state.downloads.schedule()
    }
}

private struct ComponentRow: View {
    @Environment(\.palette) private var p
    let component: EnvComponent

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(component.title).terminalFont(13, weight: .semibold).foregroundStyle(p.text)
                    if !component.required {
                        Text("選用").terminalFont(11).foregroundStyle(p.text3)
                    }
                }
                Text(component.purpose).terminalFont(12).foregroundStyle(p.text2)
                    .fixedSize(horizontal: false, vertical: true)
                detail
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            status
                .frame(minWidth: 60, alignment: .trailing)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 9)
    }

    @ViewBuilder private var detail: some View {
        switch component.state {
        case .ok(let location):
            Text(location).terminalMetric(10).foregroundStyle(p.text3)
                .lineLimit(1).truncationMode(.middle).help(location)
        case .installing(let message, let fraction):
            Text(message).terminalFont(11).foregroundStyle(p.text2)
            if let fraction { ProgressBar(value: fraction) }
        case .failed(let message):
            Text(message).terminalFont(11).foregroundStyle(p.red)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        default:
            EmptyView()
        }
    }

    @ViewBuilder private var status: some View {
        switch component.state {
        case .checking:
            TerminalStatus(title: "檢查中", color: p.text2)
        case .ok:
            TerminalStatus(title: "已就緒", color: p.green)
        case .missing:
            TerminalStatus(title: "未安裝", color: component.required ? p.amber : p.text3)
        case .installing(_, let fraction):
            Text(fraction.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "安裝中")
                .terminalMetric(11).foregroundStyle(p.text2)
        case .failed:
            TerminalStatus(title: "錯誤", color: p.red)
        }
    }
}
