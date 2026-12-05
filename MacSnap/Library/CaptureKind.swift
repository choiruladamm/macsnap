import Foundation

/// Primary content category inferred for a capture in the library.
nonisolated enum CaptureKind: Equatable, Hashable, Sendable {
    case image
    case text
    case qrCode
    case barcode

    var title: String {
        switch self {
        case .image: "Image"
        case .text: "Text"
        case .qrCode: "QR Code"
        case .barcode: "Barcode"
        }
    }

    var systemImage: String {
        switch self {
        case .image: "photo"
        case .text: "text.viewfinder"
        case .qrCode: "qrcode"
        case .barcode: "barcode"
        }
    }
}
