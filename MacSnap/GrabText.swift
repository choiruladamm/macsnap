import Foundation

/// OCR and barcode reading: barcode payload (if any) or text goes to the clipboard, with a notification.
enum GrabText {
    /// Captures an area into the save folder and writes any recognized text next to it as a sidecar `.txt`.
    static func fromArea() async {
        guard let png = await Screenshot.capture(.area, copyToClipboard: false, postNotification: false) else { return }
        guard let text = await read({
            async let barcode = BarcodeReader.payload(inImageAt: png)
            async let text = TextRecognizer.text(inImageAt: png)
            return try await (barcode, text)
        }), !text.isEmpty else { return }
        let sidecar = png.deletingPathExtension().appendingPathExtension("txt")
        do {
            try text.write(to: sidecar, atomically: true, encoding: .utf8)
            NotificationCenter.default.post(name: Screenshot.didCaptureNotification, object: png)
        } catch {
            print("MacSnap: could not write \(sidecar.path): \(error)")
        }
    }

    static func fromClipboard() async {
        guard let data = Clipboard.imageData() else {
            Notifier.post(
                "No image on the clipboard",
                body: "Copy an image first, then run Text from Clipboard."
            )
            return
        }
        await read {
            async let barcode = BarcodeReader.payload(inImageData: data)
            async let text = TextRecognizer.text(inImageData: data)
            return try await (barcode, text)
        }
    }

    @discardableResult
    private static func read(_ work: () async throws -> (barcode: String?, text: String)) async -> String? {
        do {
            let (barcode, text) = try await work()
            if let barcode {
                Clipboard.copyText(barcode)
                if let url = BarcodeReader.webURL(from: barcode) {
                    Notifier.post("Link copied", body: barcode, linkURL: url)
                } else {
                    Notifier.post("Barcode copied", body: barcode)
                }
            } else if !text.isEmpty {
                Clipboard.copyText(text)
                Notifier.post("Text copied", body: text)
            } else {
                Notifier.post(
                    "No text or barcode found",
                    body: "Try capturing a clearer or larger area."
                )
            }
            return text
        } catch {
            Notifier.post("Could not read image", body: error.localizedDescription)
            return nil
        }
    }
}
