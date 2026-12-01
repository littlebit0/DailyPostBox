import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../features/accounts/account_providers.dart';
import 'mail_api_client.dart';

final badgeServiceProvider = Provider<BadgeService>((ref) => BadgeService());

/// Unread count over the mailbox lists loaded so far.
final unreadCountProvider = Provider<int>((ref) {
  final accounts = ref.watch(accountsProvider).valueOrNull ?? const [];
  var count = 0;
  for (final account in accounts) {
    final messages = ref.watch(accountMessagesProvider(account.id)).valueOrNull;
    count += messages?.where((message) => message.unread).length ?? 0;
  }
  return count;
});

/// One widget row: "sender: subject" and the message a tap on it opens.
typedef WidgetMail = ({String line, String accountId, String messageId});

/// Channel form of the widget content; rows use the push payload keys so the
/// native side hands a tapped row back to [openRequestFrom] unchanged.
/// [showsMail] lets the Apple push extension add a new mail row on its own.
Map<String, Object> widgetPayload(int unread, List<WidgetMail> recent,
        {bool showsMail = false}) =>
    {
      'unread': unread,
      'showsMail': showsMail,
      'recent': [
        for (final mail in recent)
          {
            'line': mail.line,
            'accountId': mail.accountId,
            'providerMessageId': mail.messageId,
          },
      ],
    };

/// Newest unread mail, for the home screen widget.
final recentUnreadProvider = Provider<List<WidgetMail>>((ref) {
  final accounts = ref.watch(accountsProvider).valueOrNull ?? const [];
  final lines = <WidgetMail>[];
  for (final account in accounts) {
    final messages = ref.watch(accountMessagesProvider(account.id)).valueOrNull;
    for (final message in messages ?? const <MailSummary>[]) {
      if (message.unread) {
        lines.add((
          line: '${message.sender}: ${message.subject}',
          accountId: account.id,
          messageId: message.id,
        ));
      }
    }
  }
  // shortcut: newest first within an account only; merge by time once the list carries it.
  return lines.take(3).toList();
});

const _widgetShowsMailKey = 'widget_shows_mail';

/// Whether the home screen widget may show senders and subjects (off by
/// default: a widget is visible to anyone who sees the screen).
class WidgetShowsMailController extends Notifier<bool> {
  @override
  bool build() {
    unawaited(_load());
    return false;
  }

  Future<void> _load() async {
    try {
      final saved =
          (await SharedPreferences.getInstance()).getBool(_widgetShowsMailKey);
      if (saved != null) state = saved;
    } catch (_) {
      // Stays off.
    }
  }

  Future<void> set(bool value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance())
          .setBool(_widgetShowsMailKey, value);
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final widgetShowsMailProvider =
    NotifierProvider<WidgetShowsMailController, bool>(
        WidgetShowsMailController.new);

const badgeRefreshInterval = Duration(seconds: 30);

/// Pushes every change of the unread count to the Dock badge.
final badgeSyncProvider = Provider<void>((ref) {
  ref.listen<int>(
    unreadCountProvider,
    (_, count) => ref.read(badgeServiceProvider).setUnreadCount(count),
    fireImmediately: true,
  );
  ref.listen<(int, bool, List<WidgetMail>)>(
    _widgetContentProvider,
    (_, content) => ref
        .read(badgeServiceProvider)
        .updateWidget(content.$1, content.$3, showsMail: content.$2),
    fireImmediately: true,
  );

  // The mailbox page polls only the open account, and the server saves new
  // mail at any time, so the badge refreshes every account on its own.
  // A request still in flight is skipped: invalidating it would drop its result.
  final timer = Timer.periodic(badgeRefreshInterval, (_) {
    final accountsState = ref.read(accountsProvider);
    final accounts = accountsState.valueOrNull ?? const [];
    if (!accountsState.isLoading) ref.invalidate(accountsProvider);
    for (final account in accounts) {
      final messages = accountMessagesProvider(account.id);
      if (!ref.read(messages).isLoading) ref.invalidate(messages);
    }
  });
  ref.onDispose(timer.cancel);
});

final _widgetContentProvider =
    Provider<(int, bool, List<WidgetMail>)>((ref) {
  final showsMail = ref.watch(widgetShowsMailProvider);
  return (
    ref.watch(unreadCountProvider),
    showsMail,
    showsMail ? ref.watch(recentUnreadProvider) : const <WidgetMail>[],
  );
});

class BadgeService {
  static const _channel = MethodChannel('dailypostbox/badge');

  /// Redraws the home screen widgets (Android, iOS and macOS WidgetKit).
  Future<void> updateWidget(int unread, List<WidgetMail> recent,
      {bool showsMail = false}) async {
    if (!Platform.isAndroid && !Platform.isIOS && !Platform.isMacOS) return;
    try {
      await _channel.invokeMethod<void>(
          'updateWidget', widgetPayload(unread, recent, showsMail: showsMail));
    } on PlatformException {
      // The widget is cosmetic; ignore native failures.
    } on MissingPluginException {
      // No native side (tests).
    }
  }

  /// Shows [count] on the macOS Dock or iOS app icon; 0 clears it.
  Future<void> setUnreadCount(int count) async {
    if (!Platform.isMacOS && !Platform.isIOS) return;
    try {
      await _channel.invokeMethod<void>('setBadge', count);
    } on PlatformException {
      // The badge is cosmetic; ignore native failures.
    } on MissingPluginException {
      // No native side (tests).
    }
  }
}
