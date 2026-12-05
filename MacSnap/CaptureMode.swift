enum CaptureMode {
    case area, window, screen

    /// `screencapture` flags. `-i` shows the system selector; Space toggles area/window.
    var arguments: [String] {
        switch self {
        case .area: ["-i"]
        case .window: ["-i", "-w"]
        case .screen: []
        }
    }
}
