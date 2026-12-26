import UserNotifications
import WidgetKit

final class NotificationService: UNNotificationServiceExtension {
    override func didReceive(_ request: UNNotificationRequest, withContentHandler show: @escaping (UNNotificationContent) -> Void) {
        WidgetCenter.shared.reloadTimelines(ofKind: WidgetCache.kind)
        show(request.content.openingSealedAlert())
    }
}
