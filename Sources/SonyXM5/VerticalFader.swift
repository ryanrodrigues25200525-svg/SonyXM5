import AppKit
import SwiftUI

/// A vertical `NSSlider`. AppKit has the real thing (`isVertical`), so the fader is a native
/// control: correct appearance in light and dark, native drag, keyboard and VoiceOver behaviour.
struct VerticalFader: NSViewRepresentable {
    var label: String = ""
    let value: Double
    let range: ClosedRange<Double>
    var isEnabled: Bool = true
    /// Fires continuously while dragging, so the readout tracks the thumb.
    let onChange: (Double) -> Void
    /// Fires once when the drag ends: the value worth sending to the headphones.
    let onCommit: (Double) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FaderSlider {
        let slider = FaderSlider()
        slider.isVertical = true
        slider.sliderType = .linear
        slider.isContinuous = true
        slider.controlSize = .small
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = value
        slider.isEnabled = isEnabled
        slider.setAccessibilityLabel(label)
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.changed(_:))
        slider.onCommit = { [weak slider] in
            guard let slider else { return }
            context.coordinator.owner.onCommit(slider.doubleValue.rounded())
        }
        return slider
    }

    func updateNSView(_ slider: FaderSlider, context: Context) {
        context.coordinator.owner = self
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.isEnabled = isEnabled
        slider.setAccessibilityLabel(label)
        if !slider.isTracking, abs(slider.doubleValue - value) > 0.0001 {
            slider.doubleValue = value
        }
    }

    final class Coordinator: NSObject {
        var owner: VerticalFader

        init(_ owner: VerticalFader) {
            self.owner = owner
        }

        @objc func changed(_ sender: NSSlider) {
            owner.onChange(sender.doubleValue)
        }
    }
}

final class FaderSlider: NSSlider {
    var onCommit: (() -> Void)?
    private(set) var isTracking = false

    override func mouseDown(with event: NSEvent) {
        isTracking = true
        super.mouseDown(with: event)
        isTracking = false
        onCommit?()
    }

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
        onCommit?()
    }
}
