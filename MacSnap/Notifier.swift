import Foundation
import UserNotifications

enum Notifier {
    nonisolated static let linkCategoryIdentifier = "macsnap.link"
    nonisolated static let openActionIdentifier = "macsnap.open-link"
    nonisolated static let urlUserInfoKey = "url"

    static func registerCategories(on center: UNUserNotificationCenter = .current()) {
        let open = UNNotificationAction(
            identifier: openActionIdentifier,
            title: "Open",
            options: .foreground
        )
        let category = UNNotificationCategory(
            identifier: linkCategoryIdentifier,
            actions: [open],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    static func post(_ title: String, body: String = "", linkURL: URL? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if let linkURL {
            content.categoryIdentifier = linkCategoryIdentifier
            content.userInfo = [urlUserInfoKey: linkURL.absoluteString]
        }
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
