import SwiftUI

/// Bottom-center hint pill shown while picking a window to record.
struct RecordingWindowPickerHintView: View {
    var body: some View {
        Text("Click to record · Tab to switch · Esc to cancel")
            .font(.callout.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .fixedSize()
            .modifier(RecordingHUDBackground())
            .shadow(color: .black.opacity(0.2), radius: 10, y: 3)
    }
}
