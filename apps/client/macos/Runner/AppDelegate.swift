import Cocoa
import FlutterMacOS
import UserNotifications
import WidgetKit

@main
class AppDelegate: FlutterAppDelegate, UNUserNotificationCenterDelegate,
  FlutterAppLifecycleDelegate
{
  private var pendingTokenResult: FlutterResult?
  private var pushChannel: FlutterMethodChannel?
  // A tap that launched the app before Dart listened; Dart takes it once.
  private var launchMessage: [String: String]?
  // Menu bar unread count; hidden while there is nothing unread.
  private var statusItem: NSStatusItem?

  override func awakeFromNib() {
    super.awakeFromNib()
    // Before launch finishes: a widget row URL may be what launched the app.
    addApplicationLifecycleDelegate(self)
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    UNUserNotificationCenter.current().delegate = self
    if let controller = mainFlutterWindow?.contentViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: "dailypostbox/push",
        binaryMessenger: controller.engine.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "getDeviceToken":
          self?.requestDeviceToken(result: result)
        case "takeLaunchMessage":
          result(self?.launchMessage)
          self?.launchMessage = nil
        default:
          result(FlutterMethodNotImplemented)
        }
      }
      pushChannel = channel
    }
    if let controller = mainFlutterWindow?.contentViewController as? FlutterViewController {
      FlutterMethodChannel(
        name: "dailypostbox/badge",
        binaryMessenger: controller.engine.binaryMessenger
      ).setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "setBadge":
          guard let count = call.arguments as? Int else {
            result(FlutterMethodNotImplemented)
            return
          }
          NSApplication.shared.dockTile.badgeLabel = count > 0 ? String(count) : nil
          self?.showInMenuBar(count)
          result(nil)
        case "updateWidget":
          saveWidget(call.arguments)
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    }
    super.applicationDidFinishLaunching(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  private func showInMenuBar(_ count: Int) {
    guard count > 0 else {
      statusItem?.isVisible = false
      return
    }
    if statusItem == nil {
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
      item.button?.image = NSImage(
        systemSymbolName: "envelope.badge", accessibilityDescription: "DailyPostBox")
      item.button?.imagePosition = .imageLeading
      item.button?.target = self
      item.button?.action = #selector(bringWindowToFront)
      statusItem = item
    }
    statusItem?.button?.title = String(count)
    statusItem?.button?.toolTip = "안 읽은 메일 \(count)통"
    statusItem?.isVisible = true
  }

  @objc private func bringWindowToFront() {
    NSApp.activate(ignoringOtherApps: true)
    mainFlutterWindow?.makeKeyAndOrderFront(nil)
  }

  // Widget row clicks arrive as dailypostbox:// URLs.
  func handleOpen(_ urls: [URL]) -> Bool {
    let messages = urls.compactMap(widgetMessage)
    messages.forEach(open)
    return !messages.isEmpty
  }

  private func open(_ message: [String: String]) {
    // Kept for a cold start, where Dart asks once before it listens; a
    // running app gets the call. Opening the same message twice is harmless.
    launchMessage = message
    pushChannel?.invokeMethod("openMessage", arguments: message)
  }

  private func requestDeviceToken(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) {
      granted, error in
      DispatchQueue.main.async {
        if let error {
          result(FlutterError(code: "permission", message: error.localizedDescription, details: nil))
          return
        }
        guard granted else {
          result(FlutterError(code: "permission-denied", message: nil, details: nil))
          return
        }
        // Only the latest caller receives the token; an older request gets null.
        self.pendingTokenResult?(nil)
        self.pendingTokenResult = result
        NSApplication.shared.registerForRemoteNotifications()
      }
    }
  }

  override func application(
    _ application: NSApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    pendingTokenResult?(token)
    pendingTokenResult = nil
  }

  override func application(
    _ application: NSApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    pendingTokenResult?(
      FlutterError(code: "registration", message: error.localizedDescription, details: nil)
    )
    pendingTokenResult = nil
  }

  // Show new-mail alerts even while the app is in front.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }

  // Clicking a new-mail alert opens that message.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    if let accountId = info["accountId"] as? String,
      let messageId = info["providerMessageId"] as? String
    {
      open(["accountId": accountId, "providerMessageId": messageId])
    }
    completionHandler()
  }
}

/// Writes what the WidgetKit extension shows to the shared App Group and redraws it.
func saveWidget(_ arguments: Any?) {
  guard let arguments = arguments as? [String: Any],
    let group = Bundle.main.object(forInfoDictionaryKey: "AppGroupIdentifier") as? String,
    let defaults = UserDefaults(suiteName: group)
  else { return }
  defaults.set(arguments["unread"] as? Int ?? 0, forKey: "unread")
  defaults.set(arguments["recent"] as? [[String: String]] ?? [], forKey: "recent")
  // The notification service extension adds a new mail row only when allowed.
  defaults.set(arguments["showsMail"] as? Bool ?? false, forKey: "showsMail")
  WidgetCenter.shared.reloadAllTimelines()
}

/// dailypostbox://open?accountId=…&providerMessageId=… from a widget row.
func widgetMessage(_ url: URL) -> [String: String]? {
  guard url.scheme == "dailypostbox", url.host == "open",
    let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
    let accountId = items.first(where: { $0.name == "accountId" })?.value, !accountId.isEmpty,
    let messageId = items.first(where: { $0.name == "providerMessageId" })?.value,
    !messageId.isEmpty
  else { return nil }
  return ["accountId": accountId, "providerMessageId": messageId]
}
