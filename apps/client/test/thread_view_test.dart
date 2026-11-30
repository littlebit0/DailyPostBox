import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/account_providers.dart';
import 'package:daily_postbox/features/accounts/account_mailbox_page.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/accounts/thread_page.dart';
import 'package:daily_postbox/features/message/linked_message_body.dart';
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

MailSummary _mail(String id,
        {bool unread = false,
        String? mailbox,
        String sender = 'friend@example.com'}) =>
    MailSummary(
      id: id,
      sender: sender,
      subject: 'Plan',
      snippet: 'snippet $id',
      receivedAtLabel: 'now',
      unread: unread,
      threadId: 't1',
      mailbox: mailbox,
    );

final _thread = [
  _mail('1'),
  _mail('7', mailbox: 'Sent Messages', sender: 'me@example.com'),
  _mail('2', unread: true),
  _mail('3'),
];

class _FlagApi extends MailApiClient {
  _FlagApi() : super(baseUrl: 'http://127.0.0.1:1');

  final marked = <(String, String?)>[];

  @override
  Future<void> setMessageFlags({
    required String accountId,
    required String messageId,
    bool? seen,
    bool? flagged,
    String? mailbox,
    String? uidValidity,
  }) async {
    if (seen == true) marked.add((messageId, mailbox));
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('read messages start folded; unread and the newest start open', () {
    expect(initiallyExpanded(_thread), {'INBOX/2', 'INBOX/3'});
  });

  test('with conversation view on, a single stored message opens as a conversation', () {
    expect(inboxMessageRoute('a1', _mail('5'), threaded: true), '/accounts/a1/threads/t1');
    expect(inboxMessageRoute('a1', _mail('5'), threaded: false), '/accounts/a1/messages/5');
    const noThread = MailSummary(
      id: '6', sender: 'x', subject: 's', snippet: '', receivedAtLabel: 'now', unread: false,
    );
    expect(inboxMessageRoute('a1', noThread, threaded: true), '/accounts/a1/messages/6');
  });

  test('the conversation-view choice is saved', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await container.read(threadViewProvider.notifier).set(false);
    expect(await loadThreadView(), isFalse);
  });

  testWidgets('a conversation shows my reply from Sent and opens it from Sent',
      (tester) async {
    final requests = <MessageRequest>[];
    final api = _FlagApi();
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mailApiClientProvider.overrideWithValue(api),
          accountsProvider.overrideWith((ref) async => const [_account]),
          providersProvider.overrideWith((ref) async => const []),
          mailboxesProvider.overrideWith((ref, id) async => const []),
          threadMessagesProvider.overrideWith((ref, key) async => _thread),
          messageProvider.overrideWith((ref, request) async {
            requests.add(request);
            return MessageDetail(
              id: request.messageId,
              sender: 'friend@example.com',
              subject: 'Plan',
              body: 'body ${request.messageId}',
              links: const [],
              receivedAtLabel: 'now',
            );
          }),
        ],
        child: const DailyPostBoxApp(),
      ),
    );
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    container.read(appRouterProvider).go('/accounts/account-1/threads/t1');
    await tester.pumpAndSettle();

    // Folded rows show a snippet; open ones show their body.
    expect(find.text('snippet 1'), findsOneWidget);
    expect(find.text('body 2'), findsOneWidget);
    expect(find.text('body 1'), findsNothing);
    expect(find.textContaining('내 답장'), findsOneWidget);
    // Inline bodies use the link-cleaning launcher, as the full view does.
    expect(
      tester.widgetList<LinkedMessageBody>(find.byType(LinkedMessageBody))
          .every((body) => body.linkLauncher != null),
      isTrue,
    );
    // The unread message shown open counts as read, like opening it.
    expect(api.marked, [('2', null)]);

    await tester.tap(find.textContaining('내 답장'));
    await tester.pumpAndSettle();
    expect(find.text('body 7'), findsOneWidget);
    expect(requests.last.mailbox, 'Sent Messages');

    await tester.tap(find.text('메일 열기').first);
    await tester.pumpAndSettle();
    final page = tester.widget<MessagePage>(find.byType(MessagePage));
    expect(page.mailbox, 'Sent Messages');
  });
}
