import Foundation

/// Category of sensitive text the redact engine can find.
nonisolated enum SensitiveTextKind: String, CaseIterable, Codable, Sendable {
    case email
    case phoneNumber
    case cardNumber
    case apiKey
    case iban
}
