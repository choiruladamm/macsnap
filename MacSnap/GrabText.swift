import Foundation

/// OCR: text goes to the clipboard, with a notification.
enum GrabText {
    /// Captures an area into the save folder and writes the text next to it as a sidecar `.txt`.
    static func fromArea() async {
        guard let png = await Screenshot.capture(.area, copyToClipboard: false) else { return }
        guard let text = await recognize({ try await TextRecognizer.text(inImageAt: png) }) else { return }
        let sidecar = png.deletingPathExtension().appendingPathExtension("txt")
        do {
            try text.write(to: sidecar, atomically: true, encoding: .utf8)
        } catch {
            print("MacSnap: could not write \(sidecar.path): \(error)")
        }
    }

    static func fromClipboard() async {
        guard let data = Clipboard.imageData() else {
            Notifier.post("No image on the clipboard")
            return
        }
        await recognize { try await TextRecognizer.text(inImageData: data) }
    }

    @discardableResult
    private static func recognize(_ work: () async throws -> String) async -> String? {
        do {
            let text = try await work()
            guard !text.isEmpty else {
                Notifier.post("No text found")
                return nil
            }
            Clipboard.copyText(text)
            Notifier.post("Text copied", body: text)
            return text
        } catch {
            Notifier.post("Could not read text", body: error.localizedDescription)
            return nil
        }
    }
}
