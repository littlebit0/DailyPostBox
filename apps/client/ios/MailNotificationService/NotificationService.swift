// Shared by the iOS and macOS notification service extensions
// (macos/Runner.xcodeproj references this file too).
import UserNotifications
import WidgetKit

/// Keeps the mail widget current while the app is not running, like the
/// Android PushWidgetReceiver. The alert itself is shown unchanged.
class NotificationService: UNNotificationServiceExtension {
  override func didReceive(
    _ request: UNNotificationRequest,
    withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    saveForWidget(request.content)
    contentHandler(request.content)
  }

  /// The server's unread count (aps.badge) and, only when the server sent a
  /// preview and the user allowed mail on the widget, the new mail as the one
  /// row. Earlier rows are dropped: they may have been read elsewhere since;
  /// the app restores the full list when it runs.
  private func saveForWidget(_ content: UNNotificationContent) {
    let info = content.userInfo
    guard let unread = (info["aps"] as? [String: Any])?["badge"] as? Int,
      let group = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
      let defaults = UserDefaults(suiteName: group)
    else { return }
    var recent: [[String: String]] = []
    if unread > 0, info["preview"] as? String == "1", defaults.bool(forKey: "showsMail"),
      let accountId = info["accountId"] as? String,
      let messageId = info["providerMessageId"] as? String
    {
      recent = [
        ["line": "\(content.title): \(content.body)", "accountId": accountId, "providerMessageId": messageId]
      ]
    }
    defaults.set(unread, forKey: "unread")
    defaults.set(recent, forKey: "recent")
    WidgetCenter.shared.reloadAllTimelines()
  }
}
