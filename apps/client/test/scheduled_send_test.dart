import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
import 'package:daily_postbox/features/message/scheduled_page.dart';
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

class _ScheduleApi extends MailApiClient {
  _ScheduleApi() : super(baseUrl: 'http://127.0.0.1:1');

  final scheduled = <(List<String>, DateTime)>[];
  final cancelled = <String>[];
  final updates = <(String, DateTime?, String?)>[];
  List<ScheduledMail> items = [];

  @override
  Future<ScheduledMail> scheduleMail({
    required String accountId,
    required List<String> to,
    required String subject,
    required String body,
    required DateTime sendAt,
    List<String> cc = const [],
    List<String> bcc = const [],
    String? inReplyTo,
    List<String> references = const [],
    ForwardOf? forwardOf,
    int? followUpDays,
  }) async {
    scheduled.add((to, sendAt));
    return ScheduledMail(
      id: 's1',
      accountId: accountId,
      to: to,
      subject: subject,
      body: body,
      sendAt: sendAt,
      status: 'scheduled',
    );
  }

  @override
  Future<List<ScheduledMail>> fetchScheduledMail() async => items;

  @override
  Future<ScheduledMail> updateScheduledMail(String id,
      {DateTime? sendAt, String? subject, String? body}) async {
    updates.add((id, sendAt, subject));
    return items.first;
  }

  @override
  Future<void> cancelScheduledMail(String id) async {
    cancelled.add(id);
    items = [];
  }
}

Future<(ProviderContainer, _ScheduleApi)> _app(WidgetTester tester) async {
  final api = _ScheduleApi();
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
  testWidgets(
      'send later picks a date and time and hands the mail to the server',
      (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).go('/accounts/account-1/compose');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'friend@example.com');
    await tester.tap(find.byTooltip('나중에 보내기'));
    await tester.pumpAndSettle();
    // Date picker, then time picker: accept the defaults (tomorrow 09:00).
    await tester.tap(find.text('확인').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('확인').last);
    await tester.pumpAndSettle();

    expect(api.scheduled.single.$1, ['friend@example.com']);
    final at = api.scheduled.single.$2;
    final tomorrow = DateTime.now().add(const Duration(days: 1));
    expect([at.year, at.month, at.day, at.hour, at.minute],
        [tomorrow.year, tomorrow.month, tomorrow.day, 9, 0]);
    expect(find.byType(ComposePage), findsNothing);
  });

  testWidgets('send later with attached files keeps the draft and says why',
      (tester) async {
    final (container, api) = await _app(tester);
    container.read(appRouterProvider).push(
          '/compose/recover',
          extra: ComposeDraft(
            accountId: 'account-1',
            to: 'friend@example.com',
            subject: 'Plan',
            body: 'see file',
            attachments: [
              ComposeAttachment(
                filename: 'a.txt',
                contentType: 'text/plain',
                bytes: Uint8List.fromList([1, 2, 3]),
              ),
            ],
          ),
        );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('나중에 보내기'));
    await tester.pumpAndSettle();
    expect(api.scheduled, isEmpty);
    expect(find.textContaining('파일을 첨부한 메일은 아직 예약할 수 없습니다'), findsOneWidget);
    expect(find.byType(ComposePage), findsOneWidget);
  });

  testWidgets('the scheduled list shows failures and cancels', (tester) async {
    final (container, api) = await _app(tester);
    api.items = [
      ScheduledMail(
        id: 's1',
        accountId: 'account-1',
        to: const ['friend@example.com'],
        subject: 'Report',
        body: 'hi',
        sendAt: DateTime(2026, 12, 1, 9),
        status: 'failed',
        error: 'SMTP down',
      ),
    ];
    container.read(appRouterProvider).go('/scheduled');
    await tester.pumpAndSettle();
    expect(find.byType(ScheduledPage), findsOneWidget);
    expect(find.text('Report'), findsOneWidget);
    expect(find.textContaining('보내지 못했습니다: SMTP down'), findsOneWidget);

    await tester.tap(find.byTooltip('예약 취소'));
    await tester.pumpAndSettle();
    expect(api.cancelled, ['s1']);
    expect(find.text('예약한 메일이 없습니다'), findsOneWidget);
  });

  test('scheduled mail parses from the server', () {
    final item = ScheduledMail.fromJson({
      'id': 's1',
      'accountId': 'a1',
      'to': ['x@example.com'],
      'subject': 'Hi',
      'text': 'body',
      'sendAt': '2026-12-01T00:00:00.000Z',
      'status': 'scheduled',
    });
    expect(item.sendAt.toUtc(), DateTime.utc(2026, 12, 1));
    expect(item.body, 'body');
  });
}
