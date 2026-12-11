import SwiftUI

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: alpha)
    }
}

struct Palette {
    let isDark: Bool
    let background: Color
    let header: Color
    let panel: Color
    let raised: Color
    let field: Color
    let stroke: Color
    let frame = Color(hex: 0x8E1B20)
    let strokeStrong: Color
    let text: Color
    let text2: Color
    let text3: Color
    let accent: Color
    let accentInk: Color
    let red: Color
    let amber: Color
    let green: Color

    static let dark = Palette(
        isDark: true, background: Color(hex: 0x12110F), header: Color(hex: 0x0B0A09),
        panel: Color(hex: 0x1C1A17), raised: Color(hex: 0x29211C), field: Color(hex: 0x141210),
        stroke: Color(hex: 0x342D27), strokeStrong: Color(hex: 0x6C5D4F),
        text: Color(hex: 0xE2DBCC), text2: Color(hex: 0xBDB5A6), text3: Color(hex: 0xA19889),
        accent: Color(hex: 0xE2DBCC), accentInk: Color(hex: 0x15110D),
        red: Color(hex: 0xF1847A), amber: Color(hex: 0xD4AE68), green: Color(hex: 0x91B8A0)
    )

    static let light = Palette(
        isDark: false, background: Color(hex: 0xE9E3D8), header: Color(hex: 0xE2D9CB),
        panel: Color(hex: 0xF4EFE6), raised: Color(hex: 0xEBE1D3), field: Color(hex: 0xFAF6ED),
        stroke: Color(hex: 0xCFC3B2), strokeStrong: Color(hex: 0x8E796A),
        text: Color(hex: 0x261E18), text2: Color(hex: 0x55483D), text3: Color(hex: 0x66574A),
        accent: Color(hex: 0x78181D), accentInk: Color(hex: 0xFCF1E4),
        red: Color(hex: 0x92231F), amber: Color(hex: 0x744D16), green: Color(hex: 0x365C47)
    )
}

private struct PaletteKey: EnvironmentKey {
    static let defaultValue = Palette.dark
}

private struct InterfaceTextSizeKey: EnvironmentKey {
    static let defaultValue = InterfaceTextSize.large
}

private struct SnapshotModeKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var palette: Palette {
        get { self[PaletteKey.self] }
        set { self[PaletteKey.self] = newValue }
    }

    var interfaceTextSize: InterfaceTextSize {
        get { self[InterfaceTextSizeKey.self] }
        set { self[InterfaceTextSizeKey.self] = newValue }
    }

    var snapshotMode: Bool {
        get { self[SnapshotModeKey.self] }
        set { self[SnapshotModeKey.self] = newValue }
    }
}

enum TerminalType {
    static func display(_ size: CGFloat) -> Font {
        .system(size: size, weight: .black).width(.condensed)
    }
}

private struct TerminalFont: ViewModifier {
    @Environment(\.interfaceTextSize) private var textSize
    let baseSize: CGFloat
    let weight: Font.Weight
    let design: Font.Design

    func body(content: Content) -> some View {
        content.font(.system(size: baseSize + textSize.extraPoints, weight: weight, design: design))
    }
}

extension View {
    func terminalFont(_ size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(TerminalFont(baseSize: size, weight: weight, design: design))
    }

    func terminalMetric(_ size: CGFloat = 12) -> some View {
        terminalFont(size, weight: .medium, design: .monospaced)
    }
}

struct TerminalRule: View {
    @Environment(\.palette) private var p

    var body: some View {
        Rectangle().fill(p.stroke).frame(height: 1).accessibilityHidden(true)
    }
}

struct TerminalButtonStyle: ButtonStyle {
    @Environment(\.palette) private var p
    @Environment(\.isEnabled) private var enabled
    @Environment(\.isFocused) private var focused
    var prominent = false
    var selected = false
    var quiet = false
    var height: CGFloat = 33
    var horizontalPadding: CGFloat = 11

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .terminalFont(13, weight: prominent || selected ? .semibold : .medium)
            .lineLimit(1)
            .foregroundStyle(prominent ? p.accentInk : selected ? p.red : quiet ? p.text2 : p.text)
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: height)
            .background(prominent ? p.accent : selected || configuration.isPressed ? p.raised : quiet ? .clear : p.field)
            .overlay {
                Rectangle()
                    .strokeBorder(focused || prominent ? p.accent : selected ? p.frame : quiet ? .clear : p.strokeStrong,
                                  lineWidth: focused ? 2 : 1)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .opacity(enabled ? (configuration.isPressed && prominent ? 0.8 : 1) : 0.45)
    }
}

struct TerminalButton: View {
    let title: String
    var symbol: String? = nil
    var prominent = false
    var height: CGFloat = 33
    var fullWidth = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let symbol { Image(systemName: symbol).accessibilityHidden(true) }
                Text(title)
            }
            .frame(maxWidth: fullWidth ? .infinity : nil)
        }
        .buttonStyle(TerminalButtonStyle(prominent: prominent, height: height))
    }
}

struct TerminalIconButton: View {
    let symbol: String
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 29)
        }
        .buttonStyle(TerminalButtonStyle(height: 29, horizontalPadding: 0))
        .accessibilityLabel(title)
        .help(title)
    }
}

struct TerminalField: ViewModifier {
    @Environment(\.palette) private var p
    var active = false
    var height: CGFloat = 34

    func body(content: Content) -> some View {
        content
            .foregroundStyle(p.text)
            .padding(.horizontal, 10)
            .frame(height: height)
            .background(p.field)
            .overlay {
                Rectangle().strokeBorder(active ? p.accent : p.strokeStrong, lineWidth: active ? 2 : 1)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    func terminalField(active: Bool = false, height: CGFloat = 34) -> some View {
        modifier(TerminalField(active: active, height: height))
    }
}

struct SectionTitle: View {
    @Environment(\.palette) private var p
    let title: String
    var count: Int? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 11) {
            Text(title).terminalFont(26, weight: .bold).foregroundStyle(p.text)
                .accessibilityAddTraits(.isHeader)
            if let count {
                Text("\(count) 筆")
                    .terminalMetric().foregroundStyle(p.text3)
            }
        }
        .lineLimit(1)
    }
}

struct SectionHeader: View {
    @Environment(\.palette) private var p
    let title: String
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(title).terminalFont(14, weight: .semibold).foregroundStyle(p.text)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 6)
            if let detail {
                Text(detail).terminalMetric(11).foregroundStyle(p.text3).lineLimit(1)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(minHeight: 34)
        .background(p.header)
        .overlay(alignment: .leading) {
            Rectangle().fill(p.frame).frame(width: 3).accessibilityHidden(true)
        }
        .overlay(alignment: .top) {
            Rectangle().fill(p.frame).frame(height: 2).accessibilityHidden(true)
        }
    }
}

struct TerminalSection<Content: View>: View {
    @Environment(\.palette) private var p
    let title: String
    var detail: String? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(title: title, detail: detail)
            TerminalRule()
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(p.panel)
        .overlay { Rectangle().strokeBorder(p.stroke, lineWidth: 1).allowsHitTesting(false) }
    }
}

struct TerminalStatus: View {
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 6) {
            Rectangle().fill(color).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(title).terminalFont(12, weight: .medium).lineLimit(1)
        }
        .foregroundStyle(color)
    }
}

struct EmptyState: View {
    @Environment(\.palette) private var p
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).terminalFont(14, weight: .semibold).foregroundStyle(p.text)
            Text(text).terminalFont(13).foregroundStyle(p.text2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }
}

struct ProgressBar: View {
    @Environment(\.palette) private var p
    let value: Double
    var height: CGFloat = 4
    var fill: Color? = nil

    private var fraction: Double { min(max(value, 0), 1) }

    var body: some View {
        GeometryReader { geometry in
            Rectangle().fill(p.stroke)
                .overlay(alignment: .leading) {
                    Rectangle().fill(fill ?? p.accent).frame(width: geometry.size.width * fraction)
                }
        }
        .frame(height: height)
        .accessibilityLabel("進度")
        .accessibilityValue("\(Int(fraction * 100))%")
    }
}

struct MetaLine: View {
    @Environment(\.palette) private var p
    let parts: [String?]
    var site: String? = nil

    var body: some View {
        Text(([site] + parts).compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  "))
            .terminalFont(13).monospacedDigit()
            .foregroundStyle(p.text2)
            .lineLimit(1)
    }
}

struct Thumbnail: View {
    @Environment(\.palette) private var p
    let url: String?
    var duration: Double? = nil
    var width: CGFloat = 72
    var height: CGFloat = 44
    var symbol: String = "play.rectangle"
    var localImage: CGImage? = nil

    var body: some View {
        let frame = Rectangle().fill(p.field)
        frame
            .overlay {
                if let localImage {
                    Image(decorative: localImage, scale: 1).resizable().scaledToFill()
                } else if let url, let address = URL(string: url) {
                    AsyncImage(url: address) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        placeholder
                    }
                } else {
                    placeholder
                }
            }
            .frame(width: width, height: height)
            .clipped()
            .overlay { Rectangle().strokeBorder(p.stroke, lineWidth: 1) }
            .overlay(alignment: .bottomTrailing) {
                if let duration {
                    Text(Fmt.duration(duration))
                        .terminalMetric(9)
                        .foregroundStyle(Color(hex: 0xE2DBCC))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color(hex: 0x0B0A09, alpha: 0.9))
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("片長")
            .accessibilityValue(duration.map(Fmt.duration) ?? "")
            .accessibilityHidden(duration == nil)
    }

    private var placeholder: some View {
        Image(systemName: symbol).terminalFont(16, weight: .regular).foregroundStyle(p.text3)
    }
}

struct AppScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView {
            content().frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }
}
