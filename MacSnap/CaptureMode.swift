enum CaptureMode {
    case area, window, screen

    /// `screencapture` flags. `-i` shows the system selector; Space toggles area/window; `-x` silences sound.
    func arguments(playSound: Bool) -> [String] {
        var flags: [String] = switch self {
        case .area: ["-i"]
        case .window: ["-i", "-w"]
        case .screen: []
        }
        if !playSound {
            flags.append("-x")
        }
        return flags
    }
}
