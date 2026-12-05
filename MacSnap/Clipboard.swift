import AppKit

enum Clipboard {
    static func copyPNG(at url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
    }
}
