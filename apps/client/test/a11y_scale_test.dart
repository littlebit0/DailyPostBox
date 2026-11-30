import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

const _account = MailAccountSummary(
  id: 'account-1',
  providerId: 'gmail',
  emailAddress: 'mailbox@example.com',
  incomingProtocol: 'imap',
  authMode: 'oauth2',
  syncStatus: 'idle',
  syncError: null,
  initialSync: InitialSyncOption.recommended,
  lastSyncedAtLabel: 'now',
);
const _mail = MailSummary(
  id: 'message-1',
  sender: 'sender@example.com',
  subject: '안 읽은 메일 제목이 조금 길어도 잘리지 않아야 합니다',
  snippet: '본문 미리보기',
  receivedAtLabel: '09:30',
  unread: true,
);

Future<ProviderContainer> _pump(
  WidgetTester tester, {
  required String location,
  double scale = 1,
  Brightness brightness = Brightness.light,
  Size size = const Size(1200, 800),
}) async {
  // The view size (not just the surface) so MediaQuery sees a phone and the
  // app picks its phone layout.
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  tester.platformDispatcher.platformBrightnessTestValue = brightness;
  addTearDown(tester.platformDispatcher.clearAllTestValues);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        composeAccountsProvider.overrideWith((ref) async => const [_account]),
        accountMessagesProvider.overrideWith((ref, id) async => const [_mail]),
        messageProvider
            .overrideWith((ref, request) async => const MessageDetail(
                  id: 'message-1',
                  sender: 'sender@example.com',
                  subject: '안 읽은 메일',
                  body: '본문입니다.',
                  links: [],
                  receivedAtLabel: '09:30',
                  seen: true,
                  accountId: 'account-1',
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
  return container;
}

void main() {
  for (final (name, location) in [
    ('accounts', '/accounts'),
    ('mailbox', '/accounts/account-1/mail'),
    ('message', '/accounts/account-1/messages/message-1'),
    ('compose', '/accounts/account-1/compose'),
    ('settings', '/settings'),
  ]) {
    testWidgets('$name has no overflow at 2x text on desktop', (tester) async {
      await _pump(tester, location: location, scale: 2);
      expect(tester.takeException(), isNull);
    });
    testWidgets('$name has no overflow at 2x text on a phone', (tester) async {
      await _pump(tester,
          location: location, scale: 2, size: const Size(390, 844));
      expect(tester.takeException(), isNull);
    });
    // iOS's largest accessibility size is about 3.1x.
    testWidgets('$name has no overflow at 3x text on a phone', (tester) async {
      await _pump(tester,
          location: location, scale: 3, size: const Size(390, 844));
      expect(tester.takeException(), isNull);
    });
    testWidgets('$name keeps text contrast in the dark theme', (tester) async {
      await _pump(tester, location: location, brightness: Brightness.dark);
      await expectLater(tester, meetsGuideline(textContrastGuideline));
    });
  }
}
