import SonyMDR
import SwiftUI

/// Compact 3-way segmented control for Noise Cancelling, Off, and Ambient Sound.
struct NoiseModeSelector: View {
    @Binding var selection: NoiseMode?
    var enabled = true
    @Namespace private var modeNamespace

    private struct Entry {
        let mode: NoiseMode?
        let title: String
        let accessibilityName: String
    }

    private let entries: [Entry] = [
        Entry(mode: .noiseCancelling, title: "Cancelling", accessibilityName: "Noise Cancelling"),
        Entry(mode: nil, title: "Off", accessibilityName: "Off"),
        Entry(mode: .ambient, title: "Ambient", accessibilityName: "Ambient sound"),
    ]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(entries, id: \.title) { entry in
                let isSelected = selection == entry.mode
                Button {
                    selection = entry.mode
                } label: {
                    Text(entry.title)
                        .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .foregroundStyle(isSelected ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: Studio.thumbRadius, style: .continuous)
                                    .fill(Studio.elevated)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: Studio.thumbRadius, style: .continuous)
                                            .strokeBorder(Studio.elevatedEdge, lineWidth: 1)
                                    }
                                    .shadow(color: .black.opacity(0.06), radius: 1.5, x: 0, y: 0.5)
                                    .matchedGeometryEffect(id: "NoiseModeThumb", in: modeNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(entry.accessibilityName)
                .accessibilityLabel(entry.accessibilityName)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .focusable()
                .onKeyPress(.leftArrow) {
                    move(-1, from: entry)
                    return .handled
                }
                .onKeyPress(.rightArrow) {
                    move(1, from: entry)
                    return .handled
                }
            }
        }
        .padding(2.5)
        .frame(height: 32)
        .background(
            Studio.well,
            in: RoundedRectangle(cornerRadius: Studio.controlRadius + 1, style: .continuous)
        )
        .animation(.easeOut(duration: 0.15), value: selection)
        .opacity(enabled ? 1 : 0.45)
        .allowsHitTesting(enabled)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Noise control")
    }

    private func move(_ delta: Int, from entry: Entry) {
        guard let index = entries.firstIndex(where: { $0.title == entry.title }) else { return }
        let next = min(max(index + delta, 0), entries.count - 1)
        selection = entries[next].mode
    }
}

/// Listen-surface noise section: compact mode selector, plus Ambient level slider and Focus on Voice
/// revealed inline when Ambient mode is active.
struct ListenNoiseModule: View {
    let store: HeadphoneStore
    @State private var ambientDraft: Double = 14

    init(store: HeadphoneStore) {
        self.store = store
    }

    private var state: DeviceState { store.state }

    var body: some View {
        VStack(spacing: 0) {
            NoiseModeSelector(selection: noiseSelection, enabled: state.noise.supported)
                .padding(.horizontal, Studio.padding)
                .padding(.top, 14)
                .padding(.bottom, isAmbient ? 10 : 14)

            if isAmbient {
                VStack(spacing: 0) {
                    VStack(spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text("Ambient level")
                                .font(.consoleRow)
                            Spacer()
                            Text("\(Int(ambientDraft.rounded())) / \(state.noise.maxLevel)")
                                .font(.consoleValue)
                                .foregroundStyle(.secondary)
                        }

                        MinimalSlider(
                            value: $ambientDraft,
                            range: Double(state.noise.minLevel)...Double(max(state.noise.maxLevel, state.noise.minLevel + 1)),
                            step: 1,
                            label: "Ambient level",
                            valueText: "\(Int(ambientDraft.rounded())) of \(state.noise.maxLevel)"
                        ) { next in
                            let level = Int(next.rounded())
                            store.run { device in
                                try await device.setNoise(mode: .ambient, level: level)
                            }
                        }
                    }
                    .padding(.horizontal, Studio.padding)
                    .padding(.top, 2)
                    .padding(.bottom, 6)

                    ConsoleToggleRow(
                        title: "Focus on Voice",
                        isOn: Binding(
                            get: { state.noise.focusOnVoice },
                            set: { on in
                                store.run { device in
                                    try await device.setNoise(focusOnVoice: on)
                                }
                            }
                        )
                    )
                    .padding(.bottom, 6)
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: isAmbient)
        .disabled(!state.noise.supported)
        .opacity(state.noise.supported ? 1 : 0.45)
        .onAppear { ambientDraft = Double(state.noise.ambientLevel) }
        .onChange(of: state.noise.ambientLevel) { _, level in ambientDraft = Double(level) }
    }

    private var isAmbient: Bool {
        state.noise.enabled && state.noise.mode == .ambient
    }

    private var noiseSelection: Binding<NoiseMode?> {
        Binding(
            get: { state.noise.enabled ? state.noise.mode : nil },
            set: { selection in store.setNoise(selection) }
        )
    }
}
