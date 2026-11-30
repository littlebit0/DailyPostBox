import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var pendingTokenResult: FlutterResult?
  private var pushChannel: FlutterMethodChannel?
  // A tap that launched the app before Dart listened; Dart takes it once.
  private var launchMessage: [String: String]?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    UNUserNotificationCenter.current().delegate = self
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let channel = FlutterMethodChannel(
      name: "dailypostbox/push",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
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
    // App icon badge: the unread count while the app runs (pushes carry it otherwise).
    FlutterMethodChannel(
      name: "dailypostbox/badge",
      binaryMessenger: engineBridge.applicationRegistrar.messenger()
    ).setMethodCallHandler { call, result in
      guard call.method == "setBadge", let count = call.arguments as? Int else {
        result(FlutterMethodNotImplemented)
        return
      }
      UIApplication.shared.applicationIconBadgeNumber = max(0, count)
      result(nil)
    }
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
        UIApplication.shared.registerForRemoteNotifications()
      }
    }
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    let token = deviceToken.map { String(format: "%02x", $0) }.joined()
    pendingTokenResult?(token)
    pendingTokenResult = nil
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    pendingTokenResult?(
      FlutterError(code: "registration", message: error.localizedDescription, details: nil)
    )
    pendingTokenResult = nil
  }

  // Show new-mail alerts even while the app is in front.
  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner, .sound])
  }

  // Tapping a new-mail alert opens that message.
  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    if let accountId = info["accountId"] as? String,
      let messageId = info["providerMessageId"] as? String
    {
      let message = ["accountId": accountId, "providerMessageId": messageId]
      // Kept for a cold start, where Dart asks once before it listens; a
      // running app gets the call. Opening the same message twice is harmless.
      launchMessage = message
      pushChannel?.invokeMethod("openMessage", arguments: message)
    }
    completionHandler()
  }
}
