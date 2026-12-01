import AppKit
import SwiftUI

/// Quiet native macOS palette: neutral surfaces, crisp hairlines, monochrome controls.
enum Studio {
    static let padding: CGFloat = 18
    static let controlRadius: CGFloat = 7
    static let thumbRadius: CGFloat = 5.5
    static let rowMinHeight: CGFloat = 34
    static let panelWidth: CGFloat = 400
    static let panelHeight: CGFloat = 580

    static let faceplate = dynamic(light: 0xF8F8F8, dark: 0x161617)
    static let well = dynamic(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.055, darkAlpha: 0.06)
    static let wellHover = dynamic(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.09, darkAlpha: 0.11)
    static let elevated = dynamic(light: 0xFFFFFF, dark: 0x323236)
    static let elevatedEdge = dynamic(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.10)
    static let hairline = dynamic(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.08, darkAlpha: 0.09)
    static let hairlineStrong = dynamic(light: 0x000000, dark: 0xFFFFFF, lightAlpha: 0.16, darkAlpha: 0.18)

    static let ink = dynamic(light: 0x141415, dark: 0xF2F2F4)
    static let onInk = dynamic(light: 0xFFFFFF, dark: 0x141415)
    /// Restrained neutral tint for native switches so ON vs OFF stays distinct in both modes.
    static let switchTint = dynamic(light: 0x262628, dark: 0x8E8E93)
    /// Crisp thumb fill for horizontal sliders (white in light mode, bright neutral in dark mode).
    static let sliderThumb = dynamic(light: 0xFFFFFF, dark: 0xE5E5EA)

    static let danger = Color(nsColor: .systemRed)
    static let warning = Color(nsColor: .systemOrange)
    static let success = Color(nsColor: .systemGreen)

    private static func dynamic(
        light: UInt32,
        dark: UInt32,
        lightAlpha: CGFloat = 1,
        darkAlpha: CGFloat = 1
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return .srgb(isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
        })
    }
}

private extension NSColor {
    static func srgb(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
        )
    }
}

extension Font {
    static let consoleTitle = Font.system(size: 15, weight: .semibold)
    static let consoleSection = Font.system(size: 12, weight: .semibold)
    static let consoleRow = Font.system(size: 13)
    static let consoleCaption = Font.system(size: 11)
    static let consoleValue = Font.system(size: 11.5, weight: .medium).monospacedDigit()
    static let consoleTiny = Font.system(size: 10, weight: .medium)
}

// MARK: - Dividers & Headers

struct ConsoleDivider: View {
    var inset: CGFloat = Studio.padding

    var body: some View {
        Rectangle()
            .fill(Studio.hairline)
            .frame(height: 1)
            .padding(.horizontal, inset)
    }
}

struct ConsoleSectionTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.consoleSection)
            .foregroundStyle(.secondary)
    }
}

// MARK: - Rows

struct ConsoleRow<Trailing: View>: View {
    let title: String
    let detail: String?
    let enabled: Bool
    let indented: Bool
    let trailing: Trailing

    init(
        title: String,
        detail: String? = nil,
        enabled: Bool = true,
        indented: Bool = false,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.detail = detail
        self.enabled = enabled
        self.indented = indented
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 10) {
            if indented {
                Color.clear.frame(width: 12, height: 1)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.consoleRow)
                    .foregroundStyle(indented ? .secondary : .primary)
                    .lineLimit(1)
                if let detail {
                    Text(detail)
                        .font(.consoleCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            trailing
        }
        .padding(.horizontal, Studio.padding)
        .padding(.vertical, 6)
        .frame(minHeight: Studio.rowMinHeight)
        .contentShape(Rectangle())
        .opacity(enabled ? 1 : 0.45)
        .disabled(!enabled)
    }
}

struct ConsoleToggleRow: View {
    let title: String
    let detail: String?
    let isOn: Binding<Bool>
    let enabled: Bool

    init(
        title: String,
        detail: String? = nil,
        isOn: Binding<Bool>,
        enabled: Bool = true
    ) {
        self.title = title
        self.detail = detail
        self.isOn = isOn
        self.enabled = enabled
    }

    var body: some View {
        ConsoleRow(title: title, detail: detail, enabled: enabled) {
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .tint(Studio.switchTint)
                .disabled(!enabled)
                .accessibilityLabel(title)
        }
    }
}

struct ConsoleSelectMenu<Item: Hashable>: View {
    let items: [Item]
    let title: (Item) -> String
    let selection: Item
    let onSelect: (Item) -> Void

    var body: some View {
        Menu {
            ForEach(items, id: \.self) { item in
                Button {
                    onSelect(item)
                } label: {
                    if item == selection {
                        Label(title(item), systemImage: "checkmark")
                    } else {
                        Text(title(item))
                    }
                }
            }
        } label: {
            (
                Text(title(selection))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                + Text(" ")
                    .font(.system(size: 10))
                + Text(Image(systemName: "chevron.up.chevron.down"))
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
            )
            .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

// MARK: - Inline Notice

struct NoticeBar: View {
    let text: String
    var dismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(text)
                .font(.consoleCaption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if let dismiss {
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss notice")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Studio.well, in: RoundedRectangle(cornerRadius: Studio.controlRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Studio.controlRadius, style: .continuous)
                .strokeBorder(Studio.hairline, lineWidth: 1)
        }
    }
}

// MARK: - Buttons

struct ConsolePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Studio.onInk)
            .padding(.horizontal, 16)
            .frame(height: 30)
            .background(
                Studio.ink.opacity(configuration.isPressed ? 0.80 : 1),
                in: RoundedRectangle(cornerRadius: Studio.controlRadius, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: Studio.controlRadius, style: .continuous))
            .opacity(isEnabled ? 1 : 0.45)
    }
}

struct ConsoleFooterAction: View {
    let title: String
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

struct ConsoleIconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 26
    var prominent = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 12.5 : 10.5, weight: .medium))
                .foregroundStyle(prominent || hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: size, height: size)
                .background {
                    RoundedRectangle(cornerRadius: 6, style: .continuous).fill(
                        hovering ? Studio.wellHover : (prominent ? Studio.well : Color.clear)
                    )
                }
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}
