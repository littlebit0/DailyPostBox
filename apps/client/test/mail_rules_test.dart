import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/features/settings/mail_rules_section.dart' show senderAddressOf;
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
        {bool screening = false,
        String category = 'person',
        String? threadId,
        int threadCount = 1}) =>
    MailSummary(
      id: id,
      sender: 'sender$id@example.com',
      subject: 'subject $id',
      snippet: '',
      receivedAtLabel: 'now',
      unread: false,
      category: category,
      screening: screening,
      threadId: threadId,
      threadCount: threadCount,
    );

class _RulesApi extends MailApiClient {
  _RulesApi() : super(baseUrl: 'http://127.0.0.1:1');

  MailRules rules = const MailRules();
  bool failRules = false;
  Completer<void>? saveGate;
  final decisions = <(String, String?)>[];
  Completer<void>? decisionGate;
  final threadRequests = <bool>[];

  @override
  Future<List<MailSummary>> fetchThread(String accountId, String threadId,
      {bool screening = false}) async {
    threadRequests.add(screening);
    return const [];
  }

  @override
  Future<MailRules> fetchMailRules() async {
    if (failRules) throw StateError('offline');
    return rules;
  }

  @override
  Future<MailRules> saveMailRules(
      {bool? screening, bool? muteNewsletters, List<MailRule>? rules}) async {
    await saveGate?.future;
    return this.rules = MailRules(
      screening: screening ?? this.rules.screening,
      muteNewsletters: muteNewsletters ?? this.rules.muteNewsletters,
      rules: rules ?? this.rules.rules,
    );
  }

  @override
  Future<void> decideSender(String address, String? decision) async {
    decisions.add((address, decision));
    await decisionGate?.future;
  }

  @override
  Future<List<MailboxSummary>> fetchMailboxes(String accountId) async =>
      const [];
}

Future<(ProviderContainer, _RulesApi)> _app(WidgetTester tester,
    {List<MailSummary> Function()? mails}) async {
  final api = _RulesApi();
  await tester.binding.setSurfaceSize(const Size(1400, 1100));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        accountMessagesProvider.overrideWith((ref, id) async =>
            mails?.call() ??
            [
              _mail('1'),
              _mail('2', screening: true),
            ]),
        messageProvider
            .overrideWith((ref, request) async => const MessageDetail(
                  id: '2',
                  sender: 'New <New@Example.com>',
                  subject: 'hello',
                  body: 'hi',
                  links: [],
                  receivedAtLabel: 'now',
                  seen: true,
                )),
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
  test('sender decisions are keyed by the bare address, as the server looks them up', () {
    expect(senderAddressOf('News <news@example.com>'), 'news@example.com');
    expect(senderAddressOf('"Shop, Inc." <Sales@Shop.example>'), 'sales@shop.example');
    expect(senderAddressOf('solo@example.com'), 'solo@example.com');
  });

  test('screening mail shows only in its own tab', () {
    final items = [
      _mail('1'),
      _mail('2', screening: true),
      _mail('3', category: 'newsletter')
    ];
    expect(filterByCategory(items, null).map((m) => m.id), ['1', '3']);
    expect(filterByCategory(items, 'screening').map((m) => m.id), ['2']);
    expect(filterByCategory(items, 'newsletter').map((m) => m.id), ['3']);
  });

  testWidgets('the mailbox gets a screening tab that holds new senders',
      (tester) async {
    final (container, _) = await _app(tester);
    container.read(appRouterProvider).go('/accounts/account-1/mail');
    await tester.pumpAndSettle();
    expect(find.text('subject 2'), findsNothing);
    await tester.tap(find.widgetWithText(ChoiceChip, '심사 대기'));
    await tester.pumpAndSettle();
    expect(find.text('subject 2'), findsOneWidget);
    expect(find.text('subject 1'), findsNothing);
  });

  testWidgets('the list shows all again when the screening tab goes away',
      (tester) async {
    var mails = [_mail('1'), _mail('2', screening: true)];
    final (container, _) = await _app(tester, mails: () => mails);
    container.read(appRouterProvider).go('/accounts/account-1/mail');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '심사 대기'));
    await tester.pumpAndSettle();
    mails = [_mail('1'), _mail('2')];
    container.invalidate(accountMessagesProvider);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ChoiceChip, '심사 대기'), findsNothing);
    expect(find.text('subject 1'), findsOneWidget);
    expect(find.text('subject 2'), findsOneWidget);
  });

  testWidgets('a conversation opened from the screening tab includes screening mail',
      (tester) async {
    final (container, api) = await _app(tester, mails: () => [
          _mail('1'),
          _mail('2', screening: true, threadId: 't1', threadCount: 2),
        ]);
    container.read(appRouterProvider).go('/accounts/account-1/mail');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ChoiceChip, '심사 대기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('subject 2'));
    await tester.pumpAndSettle();
    expect(api.threadRequests, [true]);
  });

  testWidgets('deciding a sender after the message page closed is safe',
      (tester) async {
    final (container, api) = await _app(tester);
    api.decisionGate = Completer();
    container.read(appRouterProvider).go('/accounts/account-1/messages/2');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('보낸 사람 처리'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('차단(목록·알림에서 숨김)'));
    await tester.pump();
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();
    api.decisionGate!.complete();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(api.decisions, [('new@example.com', 'block')]);
  });

  testWidgets('a sender is allowed or blocked from the message',
      (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/accounts/account-1/messages/2');
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('보낸 사람 처리'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('허용'));
    await tester.pumpAndSettle();
    expect(api.decisions, [('new@example.com', 'allow')]);
  });

  testWidgets('screening and a rule are saved from settings', (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('새 발신자 심사'));
    await tester.tap(find.text('새 발신자 심사'));
    await tester.pumpAndSettle();
    expect(api.rules.screening, isTrue);

    await tester.ensureVisible(find.text('규칙 추가'));
    await tester.tap(find.text('규칙 추가'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, '포함된 글자'), 'invoice');
    await tester.tap(find.text('읽음으로 표시'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '저장'));
    await tester.pumpAndSettle();
    expect(api.rules.rules.single.contains, 'invoice');
    expect(api.rules.rules.single.markRead, isTrue);
    expect(find.textContaining('"invoice"'), findsOneWidget);
  });

  testWidgets('a second rule delete waits until the first is saved',
      (tester) async {
    final (container, api) = await _app(tester);
    api.rules = const MailRules(rules: [
      MailRule(id: 'r1', field: 'from', contains: 'one', markRead: true),
      MailRule(id: 'r2', field: 'from', contains: 'two', markRead: true),
    ]);
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();
    api.saveGate = Completer();
    final deletes = find.byTooltip('규칙 삭제');
    await tester.ensureVisible(deletes.first);
    await tester.tap(deletes.first);
    await tester.pump();
    await tester.tap(deletes.last, warnIfMissed: false);
    await tester.pump();
    api.saveGate!.complete();
    await tester.pumpAndSettle();
    expect(api.rules.rules.map((rule) => rule.id), ['r2']);
  });

  testWidgets('mail rules load again when settings reopen after a failure',
      (tester) async {
    final (container, api) = await _app(tester);
    api.failRules = true;
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();
    expect(find.text('새 발신자 심사'), findsNothing);
    api.failRules = false;
    container.read(appRouterProvider).go('/accounts/account-1/mail');
    await tester.pumpAndSettle();
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();
    expect(find.text('새 발신자 심사'), findsOneWidget);
  });

  testWidgets('a sender decision is listed and can be forgotten',
      (tester) async {
    final (container, api) = await _app(tester);
    api.rules = const MailRules(senders: {'spam@x.example': 'block'});
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('처리 지우기', skipOffstage: false));
    await tester.pumpAndSettle();
    expect(find.text('차단(목록·알림에서 숨김)'), findsOneWidget);
    await tester.tap(find.byTooltip('처리 지우기'));
    await tester.pumpAndSettle();
    expect(api.decisions, [('spam@x.example', null)]);
  });
}
