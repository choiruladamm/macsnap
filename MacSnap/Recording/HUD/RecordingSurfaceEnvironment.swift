import SwiftUI

extension EnvironmentValues {
    /// Forces the pre-macOS 26 material backdrop on the recording HUD and post-stop card.
    /// Liquid Glass needs the live window compositor, so offscreen renders (screenshots) set this.
    @Entry var recordingSurfaceUsesMaterial = false
}
