import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/accounts/mail_actions.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
import 'package:daily_postbox/features/message/message_page.dart';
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

const _mail = MailSummary(
  id: '9',
  sender: 'boss@example.com',
  subject: 'Plan',
  snippet: '',
  receivedAtLabel: 'now',
  unread: true,
);

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  final moves = <String>[];
  final flags = <bool?>[];

  @override
  Future<String?> moveMessage({
    required String accountId,
    required String messageId,
    required String action,
    String? mailbox,
    String? destination,
  }) async {
    moves.add(action);
    return 'Archive';
  }

  @override
  Future<void> setMessageFlags({
    required String accountId,
    required String messageId,
    bool? seen,
    bool? flagged,
    String? mailbox,
  }) async {
    flags.add(seen);
  }

  @override
  Future<List<MailboxSummary>> fetchMailboxes(String accountId) async =>
      const [];
}

Future<(ProviderContainer, _Api)> _app(WidgetTester tester,
    {SwipeActions swipe = defaultSwipeActions}) async {
  final api = _Api();
  await tester.binding.setSurfaceSize(const Size(1400, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        accountMessagesProvider.overrideWith((ref, id) async => const [_mail]),
        composeAccountsProvider.overrideWith((ref) async => const [_account]),
        initialSwipeActionsProvider.overrideWithValue(swipe),
        messageProvider
            .overrideWith((ref, request) async => const MessageDetail(
                  id: '9',
                  sender: 'boss@example.com',
                  subject: 'Plan',
                  body: 'hi',
                  links: [],
                  receivedAtLabel: 'now',
                  seen: true,
                  accountId: 'account-1',
                  replyTo: ['boss@example.com'],
                )),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
  await tester.pumpAndSettle();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  container.read(appRouterProvider).go('/accounts/account-1/mail');
  await tester.pumpAndSettle();
  return (container, api);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a swipe archives after the undo window; undo keeps the message',
      (tester) async {
    final (_, api) = await _app(tester);
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('Plan'), findsNothing);
    expect(find.text('보관했습니다'), findsOneWidget);
    expect(find.text('실행 취소'), findsOneWidget);
    await tester.tap(find.text('실행 취소'));
    await tester.pump();
    expect(find.text('Plan'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(api.moves, isEmpty);
    expect(find.text('Plan'), findsOneWidget);

    // Let the undo snack bar leave before the next swipe.
    await tester.pumpAndSettle();
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('Plan'), findsNothing);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(api.moves, ['archive']);
  });

  testWidgets('a swipe can be set to toggle read instead', (tester) async {
    final (_, api) = await _app(tester,
        swipe: (start: MailAction.toggleRead, end: MailAction.none));
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(api.flags, [true]);
    expect(find.text('Plan'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('e archives and r replies to the selected message',
      (tester) async {
    final (_, api) = await _app(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pumpAndSettle();
    expect(find.byType(ComposePage), findsOneWidget);
    expect(find.widgetWithText(TextField, 'Re: Plan'), findsOneWidget);
    expect(api.moves, isEmpty);
  });

  test('swipe choices are saved', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container
        .read(swipeActionsProvider.notifier)
        .set(start: MailAction.snooze);
    final saved = await loadSwipeActions();
    expect(saved.start, MailAction.snooze);
    expect(saved.end, defaultSwipeActions.end);
  });
}
