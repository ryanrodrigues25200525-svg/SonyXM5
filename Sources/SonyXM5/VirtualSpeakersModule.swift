import SwiftUI

/// Minimal Spatial Audio section: toggle row, Fixed / Head Tracked selector, Recenter,
/// Stage width slider, and one-click 7.1 driver install when not yet present.
struct VirtualSpeakersModule: View {
    let store: HeadphoneStore
    @Namespace private var modeNamespace

    init(store: HeadphoneStore) {
        self.store = store
    }

    private var spatial: SpatialAudio { store.spatial }

    var body: some View {
        VStack(spacing: 0) {
            ConsoleToggleRow(
                title: "Spatial Audio",
                detail: spatial.isOn ? spatial.activeInputPath.label : nil,
                isOn: Binding(
                    get: { spatial.isOn },
                    set: { on in if on { spatial.start() } else { spatial.stop() } }
                )
            )
            .padding(.top, 4)
            .padding(.bottom, (spatial.isOn || spatial.failure != nil || !spatial.driverInstalled || spatial.driverNeedsUpdate) ? 2 : 4)

            if let failure = spatial.failure {
                NoticeBar(text: failure) {
                    spatial.clearFailure()
                }
                .padding(.horizontal, Studio.padding)
                .padding(.bottom, 8)
            }

            if spatial.isOn {
                VStack(spacing: 10) {
                    modeSelector

                    if spatial.mode == .headTracked {
                        HStack {
                            Text(spatial.isHeadTrackingActive ? "Head tracking active" : "Waiting for headset sensor…")
                                .font(.consoleCaption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Button("Recenter") {
                                spatial.recenter()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .disabled(!spatial.isHeadTrackingActive)
                            .opacity(spatial.isHeadTrackingActive ? 1 : 0.4)
                        }
                    }

                    VStack(spacing: 6) {
                        HStack {
                            Text("Stage width")
                                .font(.consoleCaption)
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Text("\(Int((spatial.width * 100).rounded()))%")
                                .font(.consoleValue)
                                .foregroundStyle(.secondary)
                        }
                        MinimalSlider(
                            value: Binding(get: { spatial.width }, set: { spatial.width = $0 }),
                            range: 0...1,
                            label: "Stage width",
                            valueText: "\(Int((spatial.width * 100).rounded())) percent"
                        )
                    }
                }
                .padding(.horizontal, Studio.padding)
                .padding(.top, 4)
                .padding(.bottom, spatial.driverInstalled ? 10 : 6)
                .transition(.opacity)
            }

            if !spatial.driverInstalled || spatial.driverNeedsUpdate {
                HStack(spacing: 8) {
                    Text(spatial.driverInstalled ? "7.1 driver update available" : "7.1 virtual driver not installed")
                        .font(.consoleCaption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button(spatial.installingDriver ? "Installing…" : (spatial.driverInstalled ? "Update 7.1" : "Install 7.1")) {
                        spatial.installDriver()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .disabled(spatial.installingDriver)
                }
                .padding(.horizontal, Studio.padding)
                .padding(.top, spatial.isOn ? 2 : 0)
                .padding(.bottom, 8)
            }
        }
        .animation(.easeOut(duration: 0.15), value: spatial.isOn)
        .animation(.easeOut(duration: 0.15), value: spatial.mode)
        .onAppear { spatial.refreshDriverStatus() }
    }

    private var modeSelector: some View {
        HStack(spacing: 2) {
            ForEach(SpatialAudio.Mode.allCases) { entry in
                let isSelected = spatial.mode == entry
                Button {
                    spatial.mode = entry
                } label: {
                    Text(entry.title)
                        .font(.system(size: 11.5, weight: isSelected ? .medium : .regular))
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
                                    .shadow(color: .black.opacity(0.06), radius: 1, x: 0, y: 0.5)
                                    .matchedGeometryEffect(id: "SpatialModeThumb", in: modeNamespace)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(entry.title)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(2)
        .frame(height: 26)
        .background(Studio.well, in: RoundedRectangle(cornerRadius: Studio.controlRadius, style: .continuous))
    }
}
