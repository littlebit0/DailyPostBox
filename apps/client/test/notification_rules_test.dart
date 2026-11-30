import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/features/settings/notification_settings_section.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

const _account = MailAccountSummary(
  id: 'account-1',
  providerId: 'naver',
  emailAddress: 'me@example.com',
  incomingProtocol: 'imap',
  authMode: 'app-password',
  syncStatus: 'idle',
  syncError: null,
  initialSync: InitialSyncOption.recommended,
  lastSyncedAtLabel: 'now',
);

class _RulesApi extends MailApiClient {
  _RulesApi() : super(baseUrl: 'http://127.0.0.1:1');

  NotificationSettings settings = const NotificationSettings();
  final saved = <NotificationSettings>[];
  final vipCalls = <(String, bool)>[];

  @override
  Future<NotificationSettings> fetchNotificationSettings() async => settings;

  @override
  Future<NotificationSettings> saveNotificationSettings(
    NotificationSettings next,
  ) async {
    saved.add(next);
    return settings = next;
  }

  @override
  Future<NotificationSettings> setVip(String address, bool vip) async {
    vipCalls.add((address, vip));
    return settings = settings.copyWith(vips: [
      for (final item in settings.vips)
        if (item != address) item,
      if (vip) address,
    ]);
  }
}

Future<(ProviderContainer, _RulesApi)> _app(
    WidgetTester tester, String location) async {
  final api = _RulesApi();
  await tester.binding.setSurfaceSize(const Size(1400, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        accountMessagesProvider.overrideWith((ref, id) async => const []),
        messageProvider
            .overrideWith((ref, request) async => const MessageDetail(
                  id: '9',
                  sender: 'Boss <Boss@Example.com>',
                  subject: 'Plan',
                  body: 'Hi',
                  links: [],
                  receivedAtLabel: 'now',
                  seen: true,
                )),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
  await tester.pumpAndSettle();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  container.read(appRouterProvider).go(location);
  await tester.pumpAndSettle();
  return (container, api);
}

void main() {
  test('settings round-trip; no quiet hours is sent as null', () {
    const settings = NotificationSettings(vips: ['a@b.c'], showPreview: false);
    expect(settings.toJson()['quietHours'], isNull);
    final quiet = settings.copyWith(quietStart: '22:30', quietEnd: '06:00');
    final parsed = NotificationSettings.fromJson(quiet.toJson());
    expect(parsed.quietStart, '22:30');
    expect(parsed.timeZone, 'Asia/Seoul');
    expect(parsed.showPreview, isFalse);
    expect(parsed.copyWith(clearQuiet: true).hasQuietHours, isFalse);
    expect(vipAddress('Boss <Boss@Example.com>'), 'boss@example.com');
  });

  testWidgets('the sender can be marked VIP from the message', (tester) async {
    final (_, api) = await _app(tester, '/accounts/account-1/messages/9');
    await tester.tap(find.byTooltip('VIP로 지정'));
    await tester.pumpAndSettle();
    expect(api.vipCalls, [('boss@example.com', true)]);
    expect(find.byTooltip('VIP 해제'), findsOneWidget);
  });

  testWidgets('quiet hours and preview are saved from settings',
      (tester) async {
    final (_, api) = await _app(tester, '/settings');
    await tester.ensureVisible(find.text('방해 금지 시간', skipOffstage: false));
    await tester.pumpAndSettle();
    await tester.tap(find.text('방해 금지 시간'));
    await tester.pumpAndSettle();
    expect(api.saved.last.quietStart, '23:00');
    expect(api.saved.last.quietEnd, '07:00');
    expect(find.text('23:00'), findsOneWidget);

    await tester.ensureVisible(find.text('알림에 보낸 사람·제목 표시'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('알림에 보낸 사람·제목 표시'));
    await tester.pumpAndSettle();
    expect(api.saved.last.showPreview, isFalse);
    // Turning the preview off keeps the quiet hours.
    expect(api.saved.last.hasQuietHours, isTrue);
  });
}
