import SonyMDR
import SwiftUI

struct EqualizerModule: View {
    let store: HeadphoneStore

    @State private var drafts: [Double] = []

    private var state: DeviceState { store.state }
    private let faderHeight: CGFloat = 84
    private let valueHeight: CGFloat = 13
    private let bandHeight: CGFloat = 13

    private var frequencyIndices: [Int] {
        state.eq.bands.indices.filter { !state.eq.bands[$0].isClearBass }
    }

    private var bassIndex: Int? {
        state.eq.bands.firstIndex(where: { $0.isClearBass })
    }

    private var allZero: Bool {
        state.eq.levels.allSatisfy { $0 == 0 }
    }

    private var selectedPreset: EQPreset {
        allPresets.first(where: { $0.id == state.eq.presetID })
            ?? EQPreset(id: state.eq.presetID, name: EQPresetNames.name(for: state.eq.presetID))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                ConsoleSectionTitle(text: "Equalizer")

                Spacer()

                if !allPresets.isEmpty {
                    ConsoleSelectMenu(
                        items: allPresets.map(\.id),
                        title: { id in
                            allPresets.first(where: { $0.id == id })?.name ?? EQPresetNames.name(for: id)
                        },
                        selection: selectedPreset.id
                    ) { presetID in
                        store.run { device in
                            try await device.selectPreset(presetID)
                        }
                    }
                }

                if !allZero && state.eq.supported && !state.eq.bands.isEmpty {
                    Button("Reset") {
                        resetAllBands()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .help("Reset all bands to 0 dB")
                    .accessibilityLabel("Reset equalizer")
                    .accessibilityHint("Sets every band to 0 decibels")
                }
            }
            .padding(.horizontal, Studio.padding)
            .padding(.top, 12)
            .padding(.bottom, 10)

            if state.eq.bands.isEmpty {
                Text("Equalizer is not available on this headset.")
                    .font(.consoleCaption)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Studio.padding)
                    .padding(.bottom, 14)
            } else {
                HStack(spacing: 0) {
                    EqualizerRack(
                        store: store,
                        drafts: $drafts,
                        indices: frequencyIndices,
                        valueHeight: valueHeight,
                        faderHeight: faderHeight,
                        bandHeight: bandHeight
                    )

                    if let bass = bassIndex {
                        Rectangle()
                            .fill(Studio.hairline)
                            .frame(width: 1)
                            .padding(.vertical, 6)
                            .padding(.horizontal, 6)

                        EqualizerRack(
                            store: store,
                            drafts: $drafts,
                            indices: [bass],
                            valueHeight: valueHeight,
                            faderHeight: faderHeight,
                            bandHeight: bandHeight,
                            bassLabel: "Bass"
                        )
                        .frame(width: 52)
                    }
                }
                .padding(.horizontal, Studio.padding - 4)
                .padding(.bottom, 14)
            }
        }
        .disabled(!state.eq.supported)
        .opacity(state.eq.supported ? 1 : 0.45)
        .onAppear(perform: syncDrafts)
        .onChange(of: state.eq.levels) { _, _ in syncDrafts() }
        .onChange(of: state.eq.bands.count) { _, _ in syncDrafts() }
    }

    private var allPresets: [EQPreset] {
        if state.eq.presets.contains(where: { $0.id == state.eq.presetID }) {
            return state.eq.presets
        }
        var presets = state.eq.presets
        presets.append(
            EQPreset(id: state.eq.presetID, name: EQPresetNames.name(for: state.eq.presetID)))
        return presets.sorted { $0.id < $1.id }
    }

    private func syncDrafts() {
        let levels = state.eq.levels.map(Double.init)
        if drafts != levels {
            drafts = levels
        }
    }

    /// One frame for the whole band set: a single 0x58 write instead of one racing write per band.
    private func resetAllBands() {
        guard state.eq.supported else { return }
        let count = state.eq.levels.isEmpty ? state.eq.bands.count : state.eq.levels.count
        guard count > 0 else { return }
        drafts = Array(repeating: 0, count: count)
        store.run { device in
            try await device.setBands(Array(repeating: 0, count: count))
        }
    }
}

private struct EqualizerRack: View {
    let store: HeadphoneStore
    @Binding var drafts: [Double]
    let indices: [Int]
    let valueHeight: CGFloat
    let faderHeight: CGFloat
    let bandHeight: CGFloat
    var bassLabel: String? = nil

    private var state: DeviceState { store.state }
    private let gap: CGFloat = 4

    var body: some View {
        HStack(spacing: 0) {
            ForEach(indices, id: \.self) { index in
                faderCell(index: index)
            }
        }
        .frame(height: valueHeight + gap + faderHeight + gap + bandHeight)
    }

    private func faderCell(index: Int) -> some View {
        let band = index < state.eq.bands.count ? state.eq.bands[index] : nil
        let label = bassLabel ?? band?.label ?? "Band \(index + 1)"
        let voiceLabel = bassLabel != nil ? "Clear Bass band" : "\(label) band"
        let current = draft(at: index)
        return VStack(spacing: gap) {
            Text(levelLabel(at: index))
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(
                    Int(current.rounded()) == 0 ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary)
                )
                .frame(height: valueHeight)

            EQFader(
                value: current,
                range: Double(state.eq.minLevel)...Double(max(state.eq.maxLevel, state.eq.minLevel + 1)),
                label: voiceLabel,
                onChange: { next in
                    guard index < drafts.count else { return }
                    drafts[index] = next
                },
                onCommit: {
                    commitBand(at: index)
                }
            )
            .frame(height: faderHeight)

            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(height: bandHeight)
        }
        .frame(maxWidth: .infinity)
    }

    private func commitBand(at index: Int) {
        guard state.eq.supported, index < state.eq.bands.count else { return }
        let level = Int(draft(at: index).rounded())
        store.run { device in
            try await device.setBand(level: level, at: index)
        }
    }

    private func draft(at index: Int) -> Double {
        if index < drafts.count { return drafts[index] }
        return index < state.eq.levels.count ? Double(state.eq.levels[index]) : 0
    }

    private func levelLabel(at index: Int) -> String {
        let value = Int(draft(at: index).rounded())
        return value == 0 ? "0" : String(format: "%+d", value)
    }
}

private struct EQFader: View {
    let value: Double
    let range: ClosedRange<Double>
    let label: String
    let onChange: (Double) -> Void
    let onCommit: () -> Void

    @State private var hovering = false
    private let knobHeight: CGFloat = 6

    var body: some View {
        GeometryReader { proxy in
            let usable = max(proxy.size.height - knobHeight, 1)
            let span = max(range.upperBound - range.lowerBound, 1)
            let normalized = min(max((value - range.lowerBound) / span, 0), 1)
            let zeroNorm = min(max((0 - range.lowerBound) / span, 0), 1)
            let y = knobHeight / 2 + (1 - normalized) * usable
            let zeroY = knobHeight / 2 + (1 - zeroNorm) * usable
            let centerX = proxy.size.width / 2

            ZStack {
                // Full track
                Capsule()
                    .fill(Studio.hairlineStrong)
                    .frame(width: 2)
                    .frame(maxHeight: .infinity)

                // Subtle zero tick
                Rectangle()
                    .fill(Studio.hairlineStrong)
                    .frame(width: 8, height: 1)
                    .position(x: centerX, y: zeroY)

                // Active displacement bar from 0 dB to thumb
                if abs(y - zeroY) > 1 {
                    Capsule()
                        .fill(Studio.ink.opacity(0.42))
                        .frame(width: 2, height: abs(y - zeroY))
                        .position(x: centerX, y: (y + zeroY) / 2)
                }

                // Minimal hardware-style fader cap
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Studio.ink)
                    .frame(width: hovering ? 18 : 15, height: knobHeight)
                    .position(x: centerX, y: y)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        let raw = 1 - ((gesture.location.y - knobHeight / 2) / usable)
                        let next = range.lowerBound + min(max(raw, 0), 1) * span
                        let rounded = next.rounded()
                        if rounded != value {
                            onChange(rounded)
                        }
                    }
                    .onEnded { _ in
                        onCommit()
                    }
            )
            .onTapGesture(count: 2) {
                onChange(0)
                onCommit()
            }
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.1), value: hovering)
        }
        .focusable()
        .onKeyPress(.upArrow) {
            adjust(by: 1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            adjust(by: -1)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue("\(Int(value.rounded())) decibels")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(by: 1)
            case .decrement: adjust(by: -1)
            @unknown default: break
            }
        }
    }

    private func adjust(by delta: Double) {
        let next = min(max((value + delta).rounded(), range.lowerBound), range.upperBound)
        guard next != value else { return }
        onChange(next)
        onCommit()
    }
}
