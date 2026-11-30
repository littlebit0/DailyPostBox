import 'dart:async';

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
  providerId: 'naver',
  emailAddress: 'me@example.com',
  incomingProtocol: 'imap',
  authMode: 'app-password',
  syncStatus: 'idle',
  syncError: null,
  initialSync: InitialSyncOption.recommended,
  lastSyncedAtLabel: 'now',
);

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  final marks = <bool>[];
  final markedMailboxes = <String?>[];
  // When set, each request waits for its gate before it finishes.
  List<Completer<void>>? gates;
  final followUpDaysSent = <int?>[];
  final cancelled = <String>[];
  var failCancel = false;
  List<FollowUpItem> followUps = [
    FollowUpItem(
        id: 'f1',
        subject: 'Plan',
        to: const ['boss@example.com'],
        dueAt: DateTime(2026, 12, 3, 9)),
  ];

  @override
  Future<void> setReplyLater({
    required String accountId,
    required String messageId,
    required bool marked,
    String? mailbox,
  }) async {
    marks.add(marked);
    markedMailboxes.add(mailbox);
    final gate = Completer<void>();
    gates?.add(gate);
    if (gates != null) await gate.future;
  }

  @override
  Future<List<ReplyLaterItem>> fetchReplyLater() async => const [
        ReplyLaterItem(
          accountId: 'account-1',
          message: MailSummary(
            id: '9',
            sender: 'boss@example.com',
            subject: 'Need an answer',
            snippet: '',
            receivedAtLabel: 'now',
            unread: false,
          ),
        ),
      ];

  @override
  Future<List<FollowUpItem>> fetchFollowUps() async => followUps;

  @override
  Future<void> cancelFollowUp(String id) async {
    if (failCancel) throw StateError('disk full');
    cancelled.add(id);
    followUps = [];
  }

  @override
  Future<SendReceipt> sendMail({
    required String accountId,
    required List<String> to,
    required String subject,
    required String body,
    int delaySeconds = 5,
    List<String> cc = const [],
    List<String> bcc = const [],
    String? inReplyTo,
    List<String> references = const [],
    ForwardOf? forwardOf,
    int? followUpDays,
    List<ComposeAttachment> attachments = const [],
    String? idempotencyKey,
  }) async {
    followUpDaysSent.add(followUpDays);
    return const SendReceipt('s1', Duration.zero);
  }

  @override
  Future<SendOutcome> fetchSendOutcome(String id) async =>
      const SendOutcome(status: 'sent');
}

var detailLoads = 0;

Future<(ProviderContainer, _Api)> _app(WidgetTester tester) async {
  final api = _Api();
  await tester.binding.setSurfaceSize(const Size(1400, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        composeAccountsProvider.overrideWith((ref) async => const [_account]),
        accountMessagesProvider.overrideWith((ref, id) async => const []),
        messageProvider.overrideWith((ref, request) async {
          detailLoads += 1;
          return const MessageDetail(
                  id: '9',
                  sender: 'boss@example.com',
                  subject: 'Need an answer',
                  body: 'hi',
                  links: [],
                  receivedAtLabel: 'now',
                  seen: true,
                );
        }),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
  await tester.pumpAndSettle();
  return (
    ProviderScope.containerOf(tester.element(find.byType(MaterialApp))),
    api
  );
}

void main() {
  testWidgets('a message can be marked to reply later', (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/accounts/account-1/messages/9');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('나중에 답장'));
    await tester.pumpAndSettle();
    expect(api.marks, [true]);
    expect(find.byTooltip('나중에 답장 해제'), findsOneWidget);
  });

  testWidgets('a message in another folder is marked in that folder',
      (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/accounts/account-1/messages/9?mailbox=Archive');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('나중에 답장'));
    await tester.pumpAndSettle();
    expect(api.markedMailboxes, ['Archive']);
  });

  testWidgets('a second tap waits for the first request', (tester) async {
    final (container, api) = await _app(tester);
    api.gates = [];
    container.read(appRouterProvider).go('/accounts/account-1/messages/9');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('나중에 답장'));
    await tester.pump();
    await tester.tap(find.byTooltip('나중에 답장 해제'));
    await tester.pump();
    // The unmark is not sent while the mark is still on its way.
    expect(api.marks, [true]);
    api.gates![0].complete();
    await tester.pump();
    expect(api.marks, [true, false]);
    api.gates![1].complete();
    await tester.pumpAndSettle();
    expect(find.byTooltip('나중에 답장'), findsOneWidget);
  });

  testWidgets('the list shows reply-later mail and cancellable reminders',
      (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/reply-later');
    await tester.pumpAndSettle();
    expect(find.text('Need an answer'), findsOneWidget);
    expect(find.text('Plan'), findsOneWidget);
    await tester.tap(find.byTooltip('알림 취소'));
    await tester.pumpAndSettle();
    expect(api.cancelled, ['f1']);
    expect(find.text('Plan'), findsNothing);
  });

  testWidgets('a reminder that could not be cancelled says so', (tester) async {
    final (container, api) = await _app(tester);
    api.failCancel = true;
    container.read(appRouterProvider).go('/reply-later');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('알림 취소'));
    await tester.pumpAndSettle();
    expect(find.text('알림을 취소하지 못했습니다'), findsOneWidget);
    expect(find.text('Plan'), findsOneWidget);
  });

  testWidgets('the composer sends the chosen no-reply reminder',
      (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/accounts/account-1/compose');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'boss@example.com');
    await tester.tap(find.byType(DropdownButton<int?>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('3일 뒤').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpAndSettle();
    expect(api.followUpDaysSent, [3]);
    expect(find.byType(ComposePage), findsNothing);
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('a sent reply reloads the original so its mark shows cleared',
      (tester) async {
    final (container, _) = await _app(tester);
    final detail = container.listen(
        messageProvider((messageId: '9', accountId: 'account-1', remoteImages: false, mailbox: null)),
        (_, __) {});
    await tester.pumpAndSettle();
    final before = detailLoads;
    container.read(appRouterProvider).push(
          '/compose/recover',
          extra: const ComposeDraft(
            accountId: 'account-1',
            to: 'boss@example.com',
            subject: 'Re: Need an answer',
            body: 'done',
            inReplyTo: '<ask@x>',
          ),
        );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpAndSettle();
    // The server reports it sent after the first poll.
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(detailLoads, before + 1);
    detail.close();
  });

  testWidgets('a recovered failed send keeps its reminder choice', (tester) async {
    final (container, _) = await _app(tester);
    container.read(appRouterProvider).push(
          '/compose/recover',
          extra: const ComposeDraft(
            accountId: 'account-1',
            to: 'boss@example.com',
            subject: 'Plan',
            body: 'hi',
            followUpDays: 7,
          ),
        );
    await tester.pumpAndSettle();
    expect(tester.widget<DropdownButton<int?>>(find.byType(DropdownButton<int?>)).value, 7);
  });
}
