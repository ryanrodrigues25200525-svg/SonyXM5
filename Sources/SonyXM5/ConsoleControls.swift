import SwiftUI

enum ConsoleTab: String, CaseIterable, Identifiable {
    case listen, headset

    var id: String { rawValue }

    var title: String {
        switch self {
        case .listen: "Listen"
        case .headset: "Headset"
        }
    }
}

/// Understated native-style segmented tab switcher.
struct ConsoleTabBar: View {
    @Binding var selection: ConsoleTab
    @Namespace private var tabNamespace

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ConsoleTab.allCases) { tab in
                let isSelected = selection == tab
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        selection = tab
                    }
                } label: {
                    Text(tab.title)
                        .font(.system(size: 11.5, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .frame(minWidth: 48, maxWidth: .infinity)
                        .frame(height: 20)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: Studio.thumbRadius, style: .continuous)
                                    .fill(Studio.elevated)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: Studio.thumbRadius, style: .continuous)
                                            .strokeBorder(Studio.elevatedEdge, lineWidth: 1)
                                    }
                                    .shadow(color: .black.opacity(0.06), radius: 1, x: 0, y: 0.5)
                                    .matchedGeometryEffect(id: "ConsoleTabThumb", in: tabNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tab.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(2)
        .frame(height: 24)
        .background(Studio.well, in: RoundedRectangle(cornerRadius: Studio.controlRadius, style: .continuous))
        .animation(.easeOut(duration: 0.15), value: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Section")
    }
}

/// Minimal hairline horizontal slider for continuous or stepped numeric values.
struct MinimalSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    var label: String
    var valueText: String
    var onCommit: (Double) -> Void = { _ in }

    @State private var hovering = false
    private let thumbSize: CGFloat = 12

    var body: some View {
        GeometryReader { proxy in
            let usable = max(proxy.size.width - thumbSize, 1)
            let span = max(range.upperBound - range.lowerBound, 0.0001)
            let normalized = min(max((value - range.lowerBound) / span, 0), 1)
            let thumbX = thumbSize / 2 + normalized * usable

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Studio.hairlineStrong)
                    .frame(height: 2)

                Capsule()
                    .fill(Studio.ink)
                    .frame(width: max(thumbX, 2), height: 2)

                Circle()
                    .fill(Studio.sliderThumb)
                    .frame(width: hovering ? 13 : thumbSize, height: hovering ? 13 : thumbSize)
                    .overlay(Circle().strokeBorder(Studio.hairlineStrong, lineWidth: 1))
                    .shadow(color: .black.opacity(0.18), radius: 1.5, x: 0, y: 0.5)
                    .position(x: thumbX, y: proxy.size.height / 2)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let raw = (gesture.location.x - thumbSize / 2) / usable
                        let clamped = range.lowerBound + min(max(raw, 0), 1) * span
                        let next = quantize(clamped)
                        if next != value {
                            value = next
                        }
                    }
                    .onEnded { _ in
                        onCommit(value)
                    }
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.1), value: hovering)
        }
        .frame(height: 18)
        .focusable()
        .onKeyPress(.leftArrow) {
            nudge(-1)
            return .handled
        }
        .onKeyPress(.rightArrow) {
            nudge(1)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: nudge(1)
            case .decrement: nudge(-1)
            @unknown default: break
            }
        }
    }

    private func quantize(_ raw: Double) -> Double {
        guard let step, step > 0 else { return min(max(raw, range.lowerBound), range.upperBound) }
        let snapped = range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step
        return min(max(snapped, range.lowerBound), range.upperBound)
    }

    private func nudge(_ direction: Double) {
        let delta = step ?? ((range.upperBound - range.lowerBound) / 20)
        let next = quantize(value + direction * delta)
        guard next != value else { return }
        value = next
        onCommit(next)
    }
}
