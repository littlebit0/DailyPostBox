import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/ai/ai_settings.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
import 'package:daily_postbox/features/message/reply_draft.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

const _account = MailAccountSummary(
  id: 'a1',
  providerId: 'naver',
  emailAddress: 'me@example.test',
  incomingProtocol: 'imap',
  authMode: 'app-password',
  syncStatus: 'idle',
  syncError: null,
  initialSync: null,
  lastSyncedAtLabel: '',
);

const _other = MailAccountSummary(
  id: 'b1',
  providerId: 'naver',
  emailAddress: 'other@example.test',
  incomingProtocol: 'imap',
  authMode: 'app-password',
  syncStatus: 'idle',
  syncError: null,
  initialSync: null,
  lastSyncedAtLabel: '',
  aiDisabled: true,
);

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  final drafts = <String>[];
  final mailboxes = <String?>[];
  var answers = ['네, 목요일에 참석하겠습니다.', '아쉽지만 불참하겠습니다.'];
  final toggles = <bool>[];

  @override
  Future<bool> fetchAiSummaryEnabled() async => true;

  @override
  Future<String> draftReply({
    required String accountId,
    required String messageId,
    required String intent,
    String? mailbox,
  }) async {
    drafts.add('$accountId/$messageId/$intent');
    mailboxes.add(mailbox);
    return answers[(drafts.length - 1) % answers.length];
  }

  @override
  Future<void> setAccountAi(String accountId, bool enabled) async =>
      toggles.add(enabled);
}

Future<(ProviderContainer, _Api)> _app(WidgetTester tester,
    {bool consent = false}) async {
  tester.view.physicalSize = const Size(1200, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final api = _Api();
  await tester.pumpWidget(ProviderScope(
    overrides: [
      mailApiClientProvider.overrideWithValue(api),
      accountsProvider.overrideWith((ref) async => const [_account, _other]),
      providersProvider.overrideWith((ref) async => const []),
      composeAccountsProvider.overrideWith((ref) async => const [_account, _other]),
      accountMessagesProvider.overrideWith((ref, id) async => const []),
      initialAiConsentProvider.overrideWithValue(consent),
    ],
    child: const DailyPostBoxApp(),
  ));
  await tester.pumpAndSettle();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  return (container, api);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('turning AI on asks first; cancelling keeps it off',
      (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();

    await tester.tap(find.text('AI 요약·답장 초안'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Anthropic의 Claude API'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(container.read(aiConsentProvider), isFalse);

    await tester.tap(find.text('AI 요약·답장 초안'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('켜기'));
    await tester.pumpAndSettle();
    expect(container.read(aiConsentProvider), isTrue);
    expect(await loadAiConsent(), isTrue);

    // Per-account switch.
    await tester.tap(find.widgetWithText(SwitchListTile, 'me@example.test'));
    await tester.pumpAndSettle();
    expect(api.toggles, [false]);
  });

  testWidgets('a reply gets an AI draft above the quote', (tester) async {
    final (container, api) = await _app(tester, consent: true);
    container.read(appRouterProvider).go('/accounts/a1/compose',
        extra: const ReplyDraft(
          to: ['boss@example.test'],
          cc: [],
          subject: 'Re: 회의',
          body: '\n\n> 목요일 회의 참석 가능하세요?',
          sourceMessageId: 'm9',
          sourceMailbox: 'Archive',
        ));
    await tester.pumpAndSettle();
    expect(find.byType(ComposePage), findsOneWidget);

    // Sending from another account (AI off there) still drafts from the
    // account the replied-to message is in.
    await tester.tap(find.text('me@example.test').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('other@example.test').last);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('AI 답장 초안'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)),
        '목요일에 간다고');
    await tester.tap(find.text('초안 쓰기'));
    await tester.pumpAndSettle();

    expect(api.drafts, ['a1/m9/목요일에 간다고']);
    // The original's folder goes along: its UID means nothing in INBOX.
    expect(api.mailboxes, ['Archive']);
    final body = tester
        .widgetList<TextField>(find.byType(TextField))
        .map((field) => field.controller?.text ?? '')
        .firstWhere((text) => text.contains('>'));
    expect(body, startsWith('네, 목요일에 참석하겠습니다.\n\n'));
    expect(body, contains('> 목요일 회의 참석 가능하세요?'));

    // Asking again replaces that draft instead of gluing two together.
    await tester.tap(find.byTooltip('AI 답장 초안'));
    await tester.pumpAndSettle();
    await tester.enterText(
        find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)),
        '불참한다고');
    await tester.tap(find.text('초안 쓰기'));
    await tester.pumpAndSettle();
    final again = tester
        .widgetList<TextField>(find.byType(TextField))
        .map((field) => field.controller?.text ?? '')
        .firstWhere((text) => text.contains('>'));
    expect(again, startsWith('아쉽지만 불참하겠습니다.\n\n'));
    expect(again, isNot(contains('참석하겠습니다')));
    expect(again, contains('> 목요일 회의 참석 가능하세요?'));
  });

  testWidgets('no AI draft button without consent', (tester) async {
    final (container, _) = await _app(tester);
    container.read(appRouterProvider).go('/accounts/a1/compose',
        extra: const ReplyDraft(
          to: ['boss@example.test'],
          cc: [],
          subject: 'Re: 회의',
          body: '\n\n> q',
          sourceMessageId: 'm9',
        ));
    await tester.pumpAndSettle();
    expect(find.byTooltip('AI 답장 초안'), findsNothing);
  });
}
