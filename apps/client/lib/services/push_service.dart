import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/app_router.dart';
import '../features/accounts/account_providers.dart';
import 'mail_api_client.dart';

final pushServiceProvider = Provider<PushService>((ref) => PushService());

/// A message a tapped notification asks to open.
typedef OpenMessageRequest = ({String accountId, String messageId});

/// Reads `accountId`/`providerMessageId` from a push payload; null if missing.
OpenMessageRequest? openRequestFrom(Map<Object?, Object?> data) {
  final accountId = data['accountId'];
  final messageId = data['providerMessageId'];
  if (accountId is! String || messageId is! String) return null;
  if (accountId.isEmpty || messageId.isEmpty) return null;
  return (accountId: accountId, messageId: messageId);
}

/// Account and message of a foreground alert. A summary of several messages
/// has no `providerMessageId`: it is still shown, with an empty id, and a tap
/// on it opens nothing ([openRequestFrom] rejects the empty id).
OpenMessageRequest? foregroundAlertTarget(Map<Object?, Object?> data) {
  final accountId = data['accountId'];
  if (accountId is! String || accountId.isEmpty) return null;
  final messageId = data['providerMessageId'];
  return (accountId: accountId, messageId: messageId is String ? messageId : '');
}

/// One `new-mail` event from the server's /events stream (Windows alerts).
class MailEvent {
  const MailEvent({
    required this.accountId,
    required this.messageId,
    required this.from,
    required this.subject,
  });

  final String accountId;
  final String messageId;
  final String from;
  final String subject;
}

/// Splits a server-sent-events byte stream into `new-mail` events.
Stream<MailEvent> parseMailEvents(Stream<List<int>> bytes) async* {
  var event = '';
  var data = StringBuffer();
  await for (final line
      in bytes.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter())) {
    if (line.isEmpty) {
      if (event == 'new-mail' && data.isNotEmpty) {
        try {
          final json = jsonDecode(data.toString()) as Map<String, dynamic>;
          yield MailEvent(
            accountId: json['accountId'] as String,
            messageId: json['providerMessageId'] as String,
            from: json['from'] as String? ?? '',
            subject: json['subject'] as String? ?? '',
          );
        } catch (_) {
          // A malformed event is skipped; the stream keeps going.
        }
      }
      event = '';
      data = StringBuffer();
    } else if (line.startsWith('event:')) {
      event = line.substring(6).trim();
    } else if (line.startsWith('data:')) {
      data.write(line.substring(5).trimLeft());
    }
    // ":" comments (keep-alive pings) are ignored.
  }
}

class PushService {
  static const _channel = MethodChannel('dailypostbox/push');
  // Single-subscription on purpose: a tap that arrives before the router
  // listens (cold start) is buffered instead of dropped.
  final _openRequests = StreamController<OpenMessageRequest>();
  final _tokenRefreshes = StreamController<String>.broadcast();
  final _notifications = FlutterLocalNotificationsPlugin();
  bool _localReady = false;
  bool _firebaseReady = false;
  OpenMessageRequest? _lastOpen;
  DateTime _lastOpenAt = DateTime(0);

  // The same tap can arrive twice on a cold start (native call and launch
  // cache); one push is enough.
  void _addOpen(OpenMessageRequest? request) {
    if (request == null) return;
    final now = DateTime.now();
    if (request == _lastOpen && now.difference(_lastOpenAt) < const Duration(seconds: 3)) {
      return;
    }
    _lastOpen = request;
    _lastOpenAt = now;
    _openRequests.add(request);
  }

  @visibleForTesting
  void debugOpen(OpenMessageRequest request) => _addOpen(request);

  /// Tapped notifications and widget rows; listen once (the app root does).
  Stream<OpenMessageRequest> get openRequests => _openRequests.stream;

  /// New FCM tokens after a rotation, to register again with the server.
  Stream<String> get tokenRefreshes => _tokenRefreshes.stream;

  static const _registeredKey = 'push_registered';

  /// Whether the user turned push on for this device (settings "register").
  Future<bool> isRegistered() async {
    try {
      return (await SharedPreferences.getInstance()).getBool(_registeredKey) ?? false;
    } catch (_) {
      return false;
    }
  }

  Future<void> markRegistered() async {
    try {
      await (await SharedPreferences.getInstance()).setBool(_registeredKey, true);
    } catch (_) {
      // Only token refresh depends on it; registration itself succeeded.
    }
  }

  Future<void> initialize() async {
    try {
      // Notification taps (Apple) and widget row taps (all three) arrive here.
      if (Platform.isMacOS || Platform.isIOS || Platform.isAndroid) {
        _channel.setMethodCallHandler((call) async {
          if (call.method != 'openMessage') return;
          final request = openRequestFrom(call.arguments as Map? ?? const {});
          _addOpen(request);
        });
        final launch = await _channel.invokeMethod<Map<Object?, Object?>>('takeLaunchMessage');
        if (launch != null) _addOpen(openRequestFrom(launch));
      }
      if (Platform.isAndroid || Platform.isWindows) await _initLocalNotifications();
      if (Platform.isAndroid) await _initFirebase();
    } catch (_) {
      // Push is optional: the app runs without it (e.g. no Firebase config).
    }
  }

  /// Whether this platform can receive new-mail alerts.
  bool get isSupported =>
      Platform.isMacOS || Platform.isIOS || Platform.isWindows ||
      (Platform.isAndroid && _firebaseReady);

  /// Asks for notification permission and returns the push token. Windows
  /// has no push service: it gets live alerts from [listenForMail] instead,
  /// so its "token" only names this device.
  /// Throws a [PlatformException] when permission or registration fails.
  Future<String?> getDeviceToken() async {
    if (Platform.isMacOS || Platform.isIOS) {
      return _channel.invokeMethod<String>('getDeviceToken');
    }
    if (Platform.isAndroid && _firebaseReady) {
      final settings = await FirebaseMessaging.instance.requestPermission();
      if (settings.authorizationStatus == AuthorizationStatus.denied) {
        throw PlatformException(code: 'permission-denied');
      }
      // The server sends with FCM HTTP v1 `message.token`, which takes this
      // registration token; register()'s installation id is a different target.
      // ignore: deprecated_member_use
      return FirebaseMessaging.instance.getToken();
    }
    if (Platform.isWindows) return 'windows-${Platform.localHostname}';
    return null;
  }

  String get platformName {
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    return 'unknown';
  }

  /// One Android channel per account, so a busy account can be muted alone
  /// in system settings. Ids match the server's `androidChannelId`.
  Future<void> syncAccountChannels(List<({String id, String email})> accounts) async {
    if (!Platform.isAndroid || !_localReady) return;
    final android = _notifications.resolvePlatformSpecificImplementation<
        AndroidFlutterLocalNotificationsPlugin>();
    for (final account in accounts) {
      await android?.createNotificationChannel(AndroidNotificationChannel(
        androidChannelId(account.id),
        account.email,
        importance: Importance.high,
      ));
    }
  }

  /// Keeps the server's /events stream open while the app runs (Windows) and
  /// shows each new mail as a system notification. Reconnects with backoff.
  Future<void> listenForMail(
    Future<Stream<List<int>>> Function() connect, {
    required bool Function() active,
  }) async {
    if (!Platform.isWindows) return;
    var delay = const Duration(seconds: 2);
    while (active()) {
      try {
        final stream = await connect();
        delay = const Duration(seconds: 2);
        await for (final event in parseMailEvents(stream)) {
          if (!active()) return;
          await _show(event.accountId, event.messageId, event.from, event.subject);
        }
      } catch (_) {
        // Server restarting or unreachable: try again later.
      }
      await Future<void>.delayed(delay);
      if (delay < const Duration(minutes: 1)) delay *= 2;
    }
  }

  Future<void> _initLocalNotifications() async {
    await _notifications.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        windows: WindowsInitializationSettings(
          appName: 'DailyPostBox',
          appUserModelId: 'DailyPostBox.Client',
          guid: '6f1d3a52-8c1e-4f43-9a1e-2b7d0c5a9e41',
        ),
      ),
      onDidReceiveNotificationResponse: (response) {
        final payload = response.payload;
        if (payload == null) return;
        final request = openRequestFrom(jsonDecode(payload) as Map<String, dynamic>);
        _addOpen(request);
      },
    );
    final launch = await _notifications.getNotificationAppLaunchDetails();
    final payload = launch?.notificationResponse?.payload;
    if (launch?.didNotificationLaunchApp == true && payload != null) {
      _addOpen(openRequestFrom(jsonDecode(payload) as Map<String, dynamic>));
    }
    _localReady = true;
  }

  Future<void> _initFirebase() async {
    // Reads google-services.json; without it Android push stays off.
    await Firebase.initializeApp();
    _firebaseReady = true;
    // ignore: deprecated_member_use
    FirebaseMessaging.instance.onTokenRefresh.listen(_tokenRefreshes.add);
    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      final request = openRequestFrom(message.data);
      _addOpen(request);
    });
    final initial = await FirebaseMessaging.instance.getInitialMessage();
    if (initial != null) _addOpen(openRequestFrom(initial.data));
    // Android shows no notification for a message arriving in the foreground.
    FirebaseMessaging.onMessage.listen((message) {
      final notification = message.notification;
      final target = foregroundAlertTarget(message.data);
      if (target == null || notification == null) return;
      unawaited(_show(target.accountId, target.messageId,
          notification.title ?? '', notification.body ?? ''));
    });
  }

  Future<void> _show(String accountId, String messageId, String title, String body) async {
    if (!_localReady) return;
    await _notifications.show(
      id: Object.hash(accountId, messageId) & 0x7fffffff,
      title: title,
      body: body,
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(androidChannelId(accountId), accountId),
        windows: const WindowsNotificationDetails(),
      ),
      payload: jsonEncode({'accountId': accountId, 'providerMessageId': messageId}),
    );
  }
}

/// Same rule as the server's `androidChannelId`.
String androidChannelId(String accountId) {
  final safe = accountId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
  return 'mail_${safe.length > 60 ? safe.substring(0, 60) : safe}';
}

/// Opens tapped notifications, keeps Windows live alerts running and the
/// Android per-account channels in sync. Watched once by the app root.
final pushWiringProvider = Provider<void>((ref) {
  final push = ref.watch(pushServiceProvider);
  final router = ref.watch(appRouterProvider);
  // push, not go: a composer underneath keeps its unsent text.
  void open(OpenMessageRequest request) => router.push(
        '/accounts/${request.accountId}/messages/${Uri.encodeComponent(request.messageId)}',
      );
  final subscription = push.openRequests.listen(open);
  // A rotated FCM token is sent again only for devices the user registered.
  final refreshes = push.tokenRefreshes.listen((token) async {
    if (!await push.isRegistered()) return;
    try {
      await ref.read(mailApiClientProvider).registerPushToken(
            platform: push.platformName,
            token: token,
          );
    } catch (_) {
      // The next rotation or a manual registration tries again.
    }
  });
  var active = true;
  ref.onDispose(() {
    active = false;
    subscription.cancel();
    refreshes.cancel();
  });
  unawaited(push.listenForMail(
    ref.read(mailApiClientProvider).openMailEvents,
    active: () => active,
  ));
  ref.listen<AsyncValue<List<MailAccountSummary>>>(accountsProvider, (previous, next) {
    final accounts = next.valueOrNull;
    if (accounts == null) return;
    unawaited(push.syncAccountChannels([
      for (final account in accounts) (id: account.id, email: account.emailAddress),
    ]));
  }, fireImmediately: true);
});
