import CoreGraphics
import Observation

/// Live observable state driving the area-mode recording border overlay.
@Observable
final class RecordingAreaBorderModel {
    var cutoutRect: CGRect
    var isDimmed = false

    init(cutoutRect: CGRect, isDimmed: Bool = false) {
        self.cutoutRect = cutoutRect
        self.isDimmed = isDimmed
    }
}
