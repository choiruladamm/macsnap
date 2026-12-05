import AppKit

enum Clipboard {
    static func copyPNG(at url: URL) {
        guard let data = try? Data(contentsOf: url) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setData(data, forType: .png)
    }

    /// Writes one or more PNG captures to the pasteboard. Multiple captures are written as separate pasteboard items
    /// carrying both PNG image data and file URLs so image-aware and file-aware paste targets receive all items.
    static func copyPNGs(at urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count == 1, let first = urls.first {
            copyPNG(at: first)
            return
        }

        let pasteboardItems: [NSPasteboardItem] = urls.compactMap { url in
            guard let data = try? Data(contentsOf: url) else { return nil }
            let item = NSPasteboardItem()
            item.setData(data, forType: .png)
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        guard !pasteboardItems.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(pasteboardItems)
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
