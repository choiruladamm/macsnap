import Foundation

/// Primary content category inferred for a capture in the library.
nonisolated enum CaptureKind: Equatable, Hashable, Sendable {
    case image
    case recording
    case text
    case qrCode
    case barcode

    var title: String {
        switch self {
        case .image: "Image"
        case .recording: "Recording"
        case .text: "Text"
        case .qrCode: "QR Code"
        case .barcode: "Barcode"
        }
    }

    var systemImage: String {
        switch self {
        case .image: "photo"
        case .recording: "video"
        case .text: "text.viewfinder"
        case .qrCode: "qrcode"
        case .barcode: "barcode"
        }
    }
}
