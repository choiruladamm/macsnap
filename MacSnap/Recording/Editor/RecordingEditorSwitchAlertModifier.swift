import SwiftUI

/// Presents the "Export in Progress" confirmation alert when switching recordings during an active export.
struct RecordingEditorSwitchAlertModifier: ViewModifier {
    let isActive: Bool
    let nextRecordingTitle: String?
    let onConfirmSwitch: () -> Void
    let onCancelSwitch: () -> Void

    @State private var isPresented = false

    func body(content: Content) -> some View {
        content
            .onChange(of: isActive, initial: true) { _, active in
                isPresented = active
            }
            .onChange(of: isPresented) { wasPresented, nowPresented in
                if wasPresented, !nowPresented, isActive {
                    onCancelSwitch()
                }
            }
            .alert(
                "Export in Progress",
                isPresented: $isPresented,
                presenting: nextRecordingTitle
            ) { _ in
                Button("Cancel Export & Switch", role: .destructive) {
                    onConfirmSwitch()
                }
                Button("Keep Exporting", role: .cancel) {
                    onCancelSwitch()
                }
            } message: { nextTitle in
                Text("Switching to “\(nextTitle)” will cancel the current export.")
            }
    }
}

extension View {
    func recordingEditorSwitchAlert(
        isActive: Bool,
        nextRecordingTitle: String?,
        onConfirmSwitch: @escaping () -> Void,
        onCancelSwitch: @escaping () -> Void
    ) -> some View {
        modifier(
            RecordingEditorSwitchAlertModifier(
                isActive: isActive,
                nextRecordingTitle: nextRecordingTitle,
                onConfirmSwitch: onConfirmSwitch,
                onCancelSwitch: onCancelSwitch
            )
        )
    }
}
