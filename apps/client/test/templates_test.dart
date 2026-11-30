import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
import 'package:daily_postbox/features/message/reply_draft.dart';
import 'package:daily_postbox/features/message/templates.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

MailAccountSummary _account({bool forNew = true, bool forReplies = true}) =>
    MailAccountSummary(
      id: 'account-1',
      providerId: 'naver',
      emailAddress: 'me@example.com',
      incomingProtocol: 'imap',
      authMode: 'app-password',
      syncStatus: 'idle',
      syncError: null,
      initialSync: InitialSyncOption.recommended,
      lastSyncedAtLabel: 'now',
      signature: 'Kim',
      signatureForNew: forNew,
      signatureForReplies: forReplies,
    );

Future<ProviderContainer> _compose(
  WidgetTester tester, {
  required MailAccountSummary account,
  ReplyDraft? reply,
  List<MailTemplate> templates = const [],
}) async {
  await tester.binding.setSurfaceSize(const Size(1400, 1000));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        accountsProvider.overrideWith((ref) async => [account]),
        providersProvider.overrideWith((ref) async => const []),
        composeAccountsProvider.overrideWith((ref) async => [account]),
        accountMessagesProvider.overrideWith((ref, id) async => const []),
        initialTemplatesProvider.overrideWithValue(templates),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
  await tester.pumpAndSettle();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  container
      .read(appRouterProvider)
      .go('/accounts/account-1/compose', extra: reply);
  await tester.pumpAndSettle();
  return container;
}

String _body(WidgetTester tester) => tester
    .widget<TextField>(
        find.byWidgetPredicate((w) => w is TextField && w.minLines == 12))
    .controller!
    .text;

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('a template fills an empty subject and goes above the signature', () {
    const template = MailTemplate(
        name: 'Weekly', subject: 'Weekly report', body: 'Hi team,');
    final fresh = applyTemplate(template, subject: '', body: '\n\n-- \nKim');
    expect(fresh.subject, 'Weekly report');
    expect(fresh.body, 'Hi team,\n\n\n-- \nKim');
    // A reply keeps its own subject.
    expect(applyTemplate(template, subject: 'Re: Plan', body: '').subject,
        'Re: Plan');
  });

  test('templates are saved, replaced by name and removed', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final templates = container.read(templatesProvider.notifier);
    await templates
        .save(const MailTemplate(name: 'A', subject: 's1', body: 'b1'));
    await templates
        .save(const MailTemplate(name: 'B', subject: 's2', body: 'b2'));
    await templates
        .save(const MailTemplate(name: 'A', subject: 's3', body: 'b3'));
    final saved = await loadTemplates();
    expect(saved.map((t) => '${t.name}:${t.subject}'), ['A:s3', 'B:s2']);
    await templates.remove('B');
    expect((await loadTemplates()).map((t) => t.name), ['A']);
  });

  testWidgets('no signature in new mail when turned off', (tester) async {
    await _compose(tester, account: _account(forNew: false));
    expect(_body(tester), isNot(contains('Kim')));
  });

  testWidgets('no signature in replies when turned off', (tester) async {
    await _compose(
      tester,
      account: _account(forReplies: false),
      reply: const ReplyDraft(
          to: ['a@example.com'], cc: [], subject: 'Re: hi', body: '\n\n> hi'),
    );
    expect(_body(tester), isNot(contains('Kim')));
  });

  testWidgets('the signature is added to new mail by default', (tester) async {
    await _compose(tester, account: _account());
    expect(_body(tester), contains('-- \nKim'));
  });

  testWidgets('a template is picked from the composer menu', (tester) async {
    await _compose(
      tester,
      account: _account(),
      templates: const [
        MailTemplate(name: 'Weekly', subject: 'Weekly report', body: 'Hi team,')
      ],
    );
    await tester.tap(find.byTooltip('템플릿'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Weekly'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextField, 'Weekly report'), findsOneWidget);
    expect(_body(tester), startsWith('Hi team,'));
    expect(_body(tester), contains('-- \nKim'));
    expect(find.byType(ComposePage), findsOneWidget);
  });

  test('templates from a reply whose quote was edited still drop quote and signature', () {
    const quote = '\n\nOn Mon, Boss wrote:\n> plan?\n> due Friday';
    const body = 'Thanks!\n\n-- \nKim$quote';
    // A line break added at the end, and a quoted line changed.
    final edited = '${body.replaceFirst('> due Friday', '> due Monday')}\n';
    expect(
      templateTextOf(edited, quote: quote, signature: 'Kim', recovered: false),
      'Thanks!',
    );
    // Quote untouched: unchanged behaviour.
    expect(templateTextOf(body, quote: quote, signature: 'Kim', recovered: false), 'Thanks!');
  });

  test('templates from a recovered reply drop its signature and quote', () {
    const recovered = 'Thanks!\n\n-- \nKim\n\nOn Mon, Boss wrote:\n> plan?';
    expect(
      templateTextOf(recovered, quote: '', signature: 'Kim', recovered: true),
      'Thanks!',
    );
    // A recovered new mail keeps its own quoted lines.
    expect(
      templateTextOf('안내\n> 실행 명령\n추가 설명', quote: '', signature: '', recovered: false),
      '안내\n> 실행 명령\n추가 설명',
    );
    const forward = 'FYI\n\n---------- Forwarded message ----------\nFrom: a';
    expect(
      templateTextOf(forward, quote: '', signature: '', recovered: true),
      'FYI',
    );
  });

  testWidgets('a recovered reply keeps the reply signature rule', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final account = _account(forNew: false, forReplies: true);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          accountsProvider.overrideWith((ref) async => [account]),
          providersProvider.overrideWith((ref) async => const []),
          composeAccountsProvider.overrideWith((ref) async => [account]),
          accountMessagesProvider.overrideWith((ref, id) async => const []),
        ],
        child: const DailyPostBoxApp(),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    container.read(appRouterProvider).push(
          '/compose/recover',
          extra: const ComposeDraft(
            accountId: 'account-1',
            to: 'boss@example.com',
            subject: 'Re: plan',
            body: 'Thanks!\n\n-- \nKim',
            inReplyTo: '<ask@x>',
          ),
        );
    await tester.pumpAndSettle();
    // The recovered signature is adopted as the managed one, not duplicated.
    expect(RegExp('-- \nKim').allMatches(_body(tester)).length, 1);
  });
}
