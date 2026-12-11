import SwiftUI

/// Shows a source cover as soon as it is known and adds local preview controls after completion.
struct MediaArtwork: View {
    @Environment(AppState.self) private var state
    @Environment(\.palette) private var p

    let title: String
    let sourceURL: String?
    let duration: Double?
    let completedPath: String?
    var symbol = "play.rectangle"

    @State private var loaded: (request: LocalMediaPreviewRequest, preview: LocalMediaPreview)?
    @State private var showStills = false

    private var request: LocalMediaPreviewRequest? {
        guard let completedPath, LocalMediaPreviewRequest.isVideoCandidate(completedPath) else { return nil }
        return LocalMediaPreviewRequest(path: completedPath, ffmpegPath: state.engine.ffmpegPath, kind: .poster)
    }

    var body: some View {
        if let request {
            let result = loaded?.request == request ? loaded?.preview : nil
            Group {
                if let result, result.poster == nil {
                    thumbnail()
                } else {
                    Button { showStills = true } label: {
                        thumbnail(result?.poster?.image)
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "rectangle.on.rectangle")
                                    .terminalFont(8, weight: .semibold)
                                    .foregroundStyle(Color(hex: 0xF0EBE1))
                                    .padding(3)
                                    .background(Color(hex: 0x0B0A09, alpha: 0.84))
                                    .accessibilityHidden(true)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("查看劇照，\(title)")
                    .help("查看影片前、中、後三張劇照")
                }
            }
            .sheet(isPresented: $showStills) {
                MediaStillsSheet(title: title, request: LocalMediaPreviewRequest(
                    path: request.path, ffmpegPath: request.ffmpegPath, kind: .stills
                ))
                .environment(\.palette, p)
            }
            .task(id: request) {
                let preview = await LocalMediaPreviewStore.shared.load(request)
                if !Task.isCancelled { loaded = (request, preview) }
            }
        } else if sourceURL != nil || completedPath != nil {
            thumbnail()
        }
    }

    private func thumbnail(_ image: CGImage? = nil) -> some View {
        Thumbnail(url: sourceURL, duration: duration, width: 72, height: 44, symbol: symbol, localImage: image)
    }
}

private struct MediaStillsSheet: View {
    @Environment(\.palette) private var p
    @Environment(\.dismiss) private var dismiss
    let title: String
    let request: LocalMediaPreviewRequest
    @State private var preview: LocalMediaPreview?

    private let labels = ["片頭", "中段", "片尾"]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: "影片劇照")
            VStack(alignment: .leading, spacing: 14) {
                Text(title)
                    .terminalFont(16, weight: .semibold)
                    .foregroundStyle(p.text)
                    .lineLimit(2)
                    .help(title)
                if let preview {
                    switch preview {
                    case .frames(let frames):
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(labels.indices, id: \.self) { index in
                                still(label: labels[index], frame: frames.indices.contains(index) ? frames[index] : nil)
                            }
                        }
                    case .missing:
                        EmptyState(title: "找不到影片檔案", text: "確認外接磁碟已連接，或檔案是否已移動。")
                    case .unavailable:
                        EmptyState(title: "無法讀取影片影格", text: "可試著用播放器開啟檔案，確認影片能播放。")
                    }
                } else {
                    HStack(spacing: 9) {
                        ProgressView().controlSize(.small)
                        Text("正在擷取三張劇照…").terminalFont(13).foregroundStyle(p.text2)
                    }
                    .frame(minHeight: 132)
                }
                HStack {
                    Spacer()
                    TerminalButton(title: "開啟影片", symbol: "play.rectangle") {
                        AppState.open(request.path)
                    }
                    .disabled(isMissing)
                    TerminalButton(title: "關閉", prominent: true) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(15)
        }
        .frame(width: 680)
        .background(p.panel)
        .task(id: request) {
            let result = await LocalMediaPreviewStore.shared.load(request)
            if !Task.isCancelled { preview = result }
        }
    }

    private var isMissing: Bool {
        if case .missing = preview { return true }
        return false
    }

    private func still(label: String, frame: LocalMediaFrame?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Rectangle().fill(p.field)
                .aspectRatio(16.0 / 9, contentMode: .fit)
                .overlay {
                    if let frame {
                        Image(frame.image, scale: 1, label: Text(label + "劇照")).resizable().scaledToFit()
                    } else {
                        Text("無法擷取").terminalFont(12).foregroundStyle(p.text3)
                    }
                }
                .clipped()
                .overlay { Rectangle().strokeBorder(p.stroke, lineWidth: 1) }
            HStack {
                Text(label).terminalFont(12, weight: .semibold).foregroundStyle(p.text)
                Spacer(minLength: 5)
                if let frame, frame.seconds.isFinite, frame.seconds >= 0 {
                    Text(Fmt.duration(frame.seconds)).terminalMetric(11).foregroundStyle(p.text2)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }
}
