import 'dart:async';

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

const _otherAccount = MailAccountSummary(
  id: 'account-2',
  providerId: 'naver',
  emailAddress: 'other@example.com',
  incomingProtocol: 'imap',
  authMode: 'app-password',
  syncStatus: 'idle',
  syncError: null,
  initialSync: InitialSyncOption.recommended,
  lastSyncedAtLabel: 'now',
);

const _detail = MessageDetail(
  id: '9',
  sender: 'boss@example.com',
  subject: 'Plan',
  body: 'hi',
  links: [],
  receivedAtLabel: 'now',
  seen: true,
  accountId: 'account-1',
  replyTo: ['boss@example.com'],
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
  var searches = 0;
  // Fails the next undo (seen: false) once.
  var failUndo = false;

  @override
  Future<List<MailSummary>> searchAccountMessages(
      String accountId, String query) async {
    searches++;
    final seen = flags.lastOrNull ?? false;
    return [
      MailSummary(
        id: '9',
        sender: 'boss@example.com',
        subject: 'Plan',
        snippet: '',
        receivedAtLabel: 'now',
        unread: !seen,
      ),
    ];
  }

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
    String? uidValidity,
  }) async {
    if (failUndo && seen == false) {
      failUndo = false;
      throw Exception('offline');
    }
    flags.add(seen);
  }

  @override
  Future<List<MailboxSummary>> fetchMailboxes(String accountId) async =>
      const [];
}

Future<(ProviderContainer, _Api)> _app(WidgetTester tester,
    {SwipeActions swipe = defaultSwipeActions,
    String protocol = 'imap',
    Future<MessageDetail> Function()? detail,
    void Function()? onDetail}) async {
  final api = _Api();
  final account = MailAccountSummary(
    id: _account.id,
    providerId: _account.providerId,
    emailAddress: _account.emailAddress,
    incomingProtocol: protocol,
    authMode: _account.authMode,
    syncStatus: _account.syncStatus,
    syncError: null,
    initialSync: _account.initialSync,
    lastSyncedAtLabel: _account.lastSyncedAtLabel,
  );
  await tester.binding.setSurfaceSize(const Size(1400, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        accountsProvider
            .overrideWith((ref) async => [account, _otherAccount]),
        providersProvider.overrideWith((ref) async => const []),
        // The server drops a moved mail from the list.
        accountMessagesProvider.overrideWith((ref, id) async =>
            id == _account.id && api.moves.isEmpty ? const [_mail] : const []),
        composeAccountsProvider.overrideWith((ref) async => const [_account]),
        initialSwipeActionsProvider.overrideWithValue(swipe),
        messageProvider.overrideWith((ref, request) {
          onDetail?.call();
          return detail?.call() ?? Future.value(_detail);
        }),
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

  testWidgets('once the move starts, a lingering undo button is taken away',
      (tester) async {
    // With a screen reader on, a snack bar with an action stays up.
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(accessibleNavigation: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final (_, api) = await _app(tester);
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(api.moves, ['archive']);
    expect(find.text('실행 취소'), findsNothing);
  });

  testWidgets('a POP3 account offers no move by swipe or shortcut',
      (tester) async {
    final (_, api) = await _app(tester, protocol: 'pop3');
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('Plan'), findsOneWidget);
    expect(find.text('보관했습니다'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(api.moves, isEmpty);
    expect(find.text('Plan'), findsOneWidget);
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

  testWidgets('a read swipe drops the cached detail, so it reloads',
      (tester) async {
    var loads = 0;
    final (container, _) = await _app(tester,
        swipe: (start: MailAction.toggleRead, end: MailAction.none),
        onDetail: () => loads++);
    const request = (
      messageId: '9',
      accountId: 'account-1',
      remoteImages: false,
      mailbox: null,
    );
    container.listen(messageProvider(request), (_, __) {});
    await tester.pumpAndSettle();
    expect(loads, 1);
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(loads, 2);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('a read swipe in search results re-runs the search',
      (tester) async {
    final (_, api) = await _app(tester,
        swipe: (start: MailAction.toggleRead, end: MailAction.none));
    await tester.enterText(find.byType(TextField), 'boss');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(api.searches, 1);
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(api.searches, 2);
    // The refreshed row is read now, so the next swipe marks it unread.
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(api.flags, [true, false]);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('a failed undo says so and can be tried again', (tester) async {
    final (_, api) = await _app(tester,
        swipe: (start: MailAction.toggleRead, end: MailAction.none));
    api.failUndo = true;
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('실행 취소'));
    await tester.pumpAndSettle();
    expect(find.text('실행 취소하지 못했습니다'), findsOneWidget);
    await tester.tap(find.text('다시 시도'));
    await tester.pumpAndSettle();
    expect(api.flags, [true, false]);
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('a finished move stops hiding the message key', (tester) async {
    final (container, api) = await _app(tester);
    await tester.drag(find.text('Plan'), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(container.read(pendingMovesProvider), isNotEmpty);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(api.moves, ['archive']);
    expect(find.text('Plan'), findsNothing);
    expect(container.read(pendingMovesProvider), isEmpty);
  });

  testWidgets('a reply waits for the detail but not across an account switch',
      (tester) async {
    final loading = Completer<MessageDetail>();
    final (container, _) = await _app(tester, detail: () => loading.future);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyJ);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
    await tester.pump();
    final router = container.read(appRouterProvider);
    router.go('/accounts/account-2/mail');
    await tester.pumpAndSettle();
    loading.complete(_detail);
    await tester.pumpAndSettle();
    expect(find.byType(ComposePage), findsNothing);
    expect(router.routeInformationProvider.value.uri.path,
        '/accounts/account-2/mail');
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
