import AppKit

enum Clipboard {
    static func copyPNG(at url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
    }

    static func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// PNG or TIFF image data, e.g. from a screenshot or an image copied in a browser.
    static func imageData() -> Data? {
        NSPasteboard.general.data(forType: .png) ?? NSPasteboard.general.data(forType: .tiff)
    }
}
