import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  final replies = <String>[];

  // Opening marks it read; succeed so no error snack bar queues up.
  @override
  Future<void> setMessageFlags({
    required String accountId,
    required String messageId,
    bool? seen,
    bool? flagged,
    String? mailbox,
    String? uidValidity,
  }) async {}

  @override
  Future<void> replyToInvite({
    required String accountId,
    required String messageId,
    required String response,
    String? mailbox,
  }) async =>
      replies.add('$accountId/$messageId/$response');

  @override
  Future<String> fetchInviteCalendar({
    required String accountId,
    required String messageId,
    String? mailbox,
  }) async =>
      'BEGIN:VCALENDAR\r\nMETHOD:PUBLISH\r\n';
}

Widget _page(_Api api, CalendarInvite invite, List<String> opened,
        {bool desktop = true}) =>
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        openCalendarFileProvider.overrideWithValue(desktop
            ? (ics) async {
                opened.add(ics);
                return true;
              }
            : null),
        messageProvider.overrideWith((ref, request) async => MessageDetail(
              id: '1',
              sender: 'boss@example.test',
              subject: 'Invite',
              body: '',
              links: const [],
              receivedAtLabel: 'now',
              invite: invite,
            )),
      ],
      child: const MaterialApp(
          home: MessagePage(messageId: '1', accountId: 'a1')),
    );

void main() {
  final request = CalendarInvite.fromJson({
    'method': 'REQUEST',
    'summary': 'Design review',
    'start': '2026-12-01T09:00:00Z',
    'organizer': 'Kim',
  });

  testWidgets('accepting sends the reply and adding hands the event over',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final api = _Api();
    final opened = <String>[];
    await tester.pumpWidget(_page(api, request, opened));
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(ChoiceChip, '수락'));
    await tester.pumpAndSettle();
    expect(api.replies, ['a1/1/accepted']);
    expect(find.text('수락을 주최자에게 보냈습니다.'), findsOneWidget);
    expect(
        tester.widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '수락')).selected,
        isTrue);

    await tester.tap(find.text('캘린더에 추가'));
    await tester.pumpAndSettle();
    expect(opened.single, contains('METHOD:PUBLISH'));
  });

  testWidgets('a cancelled invite offers no reply; phones get no add button',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final cancelled = CalendarInvite.fromJson({
      'method': 'CANCEL',
      'summary': 'Design review',
      'start': '2026-12-01T09:00:00Z',
      'organizer': 'Kim',
    });
    await tester.pumpWidget(_page(_Api(), cancelled, []));
    await tester.pumpAndSettle();
    expect(find.byType(ChoiceChip), findsNothing);
    expect(find.text('캘린더에 추가'), findsNothing);
  });

  testWidgets('without a calendar opener only the replies show',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_page(_Api(), request, [], desktop: false));
    await tester.pumpAndSettle();
    expect(find.byType(ChoiceChip), findsNWidgets(3));
    expect(find.text('캘린더에 추가'), findsNothing);
  });
}
