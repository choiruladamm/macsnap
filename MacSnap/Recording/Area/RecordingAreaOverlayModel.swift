import Foundation
import Observation

/// Observable state shared between `RecordingAreaCanvasView` and its embedded SwiftUI inline bar.
@Observable
final class RecordingAreaOverlayModel {
    var aspectPreset: RecordingAreaAspectPreset = .free
    var sizeText = ""
    var isEditingSize = false
    var hasLastArea: Bool
    var pixelWidth = 0
    var pixelHeight = 0

    init(hasLastArea: Bool = false) {
        self.hasLastArea = hasLastArea
    }

    func updatePixelSize(width: Int, height: Int) {
        pixelWidth = width
        pixelHeight = height
        if !isEditingSize {
            sizeText = "\(width) × \(height)"
        }
    }

    func restoreFormattedSizeText() {
        sizeText = "\(pixelWidth) × \(pixelHeight)"
        isEditingSize = false
    }
}
