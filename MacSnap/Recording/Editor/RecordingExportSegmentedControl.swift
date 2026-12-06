import SwiftUI

/// Equal-width macOS `NSSegmentedControl` bridge for the Recording Editor export sheet.
///
/// SwiftUI's macOS `.pickerStyle(.segmented)` sizes segments to fit their labels rather than
/// filling the proposed width, which causes two-option MP4 pickers and four-option GIF pickers
/// to render at mismatched widths and offsets. Wrapping `NSSegmentedControl` with
/// `segmentDistribution = .fillEqually` keeps every option row native, accessible, and aligned
/// to the exact same width.
struct RecordingExportSegmentedControl<Option: Hashable>: NSViewRepresentable {
    let title: String
    let options: [Option]
    @Binding var selection: Option
    let label: (Option) -> String

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let labels = options.map(label)
        let control = NSSegmentedControl(
            labels: labels,
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.selectionChanged(_:))
        )
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(title)
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.required, for: .vertical)
        control.setContentCompressionResistancePriority(.required, for: .vertical)
        syncSelection(on: control)
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.parent = self
        let labels = options.map(label)
        if control.segmentCount != labels.count {
            control.segmentCount = labels.count
        }
        for (index, text) in labels.enumerated() where control.label(forSegment: index) != text {
            control.setLabel(text, forSegment: index)
        }
        control.segmentDistribution = .fillEqually
        control.setAccessibilityLabel(title)
        control.isEnabled = context.environment.isEnabled
        syncSelection(on: control)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: NSSegmentedControl,
        context: Context
    ) -> CGSize? {
        let fitting = nsView.fittingSize
        let width = proposal.width ?? fitting.width
        return CGSize(width: max(width, fitting.width), height: fitting.height)
    }

    private func syncSelection(on control: NSSegmentedControl) {
        let targetIndex = options.firstIndex(of: selection) ?? -1
        if control.selectedSegment != targetIndex {
            control.selectedSegment = targetIndex
        }
    }

    final class Coordinator: NSObject {
        var parent: RecordingExportSegmentedControl

        init(parent: RecordingExportSegmentedControl) {
            self.parent = parent
        }

        @objc func selectionChanged(_ sender: NSSegmentedControl) {
            let index = sender.selectedSegment
            guard parent.options.indices.contains(index) else { return }
            let next = parent.options[index]
            if parent.selection != next {
                parent.selection = next
            }
        }
    }
}
