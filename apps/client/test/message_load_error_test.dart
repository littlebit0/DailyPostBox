import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

void main() {
  // A widget row or notification can open mail whose account can no longer
  // sign in; the page must show its own error instead of throwing in build.
  testWidgets('a failed message load shows the error text, not a crash',
      (tester) async {
    await tester.pumpWidget(ProviderScope(
      overrides: [
        mailApiClientProvider
            .overrideWithValue(MailApiClient(baseUrl: 'http://127.0.0.1:1')),
        messageProvider.overrideWith(
            (ref, request) async => throw Exception('server 500')),
      ],
      child: const MaterialApp(
          home: MessagePage(messageId: '73', accountId: 'a1')),
    ));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(
        find.byWidgetPredicate((w) =>
            w is Text &&
            (w.data == '메일 본문을 불러오지 못했습니다' ||
                w.data == 'Could not open this message')),
        findsOneWidget);
  });
}
