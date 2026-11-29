import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/account_mailbox_page.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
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

Future<ProviderContainer> _app(WidgetTester tester, String location) async {
  await tester.binding.setSurfaceSize(const Size(1200, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        accountMessagesProvider.overrideWith((ref, id) async => const []),
        messageProvider
            .overrideWith((ref, request) async => const MessageDetail(
                  id: 'm1',
                  sender: 'a@example.com',
                  subject: 'Hi',
                  body: 'b',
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
  return container;
}

bool _focusIn(String region) =>
    FocusManager.instance.primaryFocus?.ancestors
        .any((node) => node.debugLabel == region) ??
    false;

void main() {
  testWidgets('Ctrl+1 moves focus to the sidebar and Ctrl+2 back to the page',
      (tester) async {
    await _app(tester, '/accounts/account-1/mail');
    final sidebar = find.bySemanticsLabel('사이드바');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(_focusIn('sidebar'), isTrue);

    // Tab stays in reading order inside the sidebar.
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(_focusIn('sidebar'), isTrue);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(_focusIn('content'), isTrue);
    expect(sidebar, findsWidgets);
  });

  testWidgets('Esc on a message goes back to the mailbox', (tester) async {
    await _app(tester, '/accounts/account-1/messages/m1');
    expect(find.byType(MessagePage), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(MessagePage), findsNothing);
    expect(find.byType(AccountMailboxPage), findsOneWidget);
  });
}
