import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

void main() {
  for (final (status, text) in [
    ('verified', '서명 확인됨 · alice@example.test'),
    ('autocrypt', '키 주인은 확인하지 않았습니다'),
    ('invalid', '서명이 맞지 않습니다'),
    ('mismatch', '서명한 사람이 보낸 사람과 다릅니다'),
    ('untrusted', '신뢰할 수 있는 인증서가 아닙니다'),
    ('unknown_signer', '확인할 공개 키가 메일에 없습니다'),
    ('expired', '인증서가 만료되었습니다 · alice@example.test'),
  ]) {
    testWidgets('shows the server signature check: $status', (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final detail = MessageDetail.fromJson({
        'id': '1',
        'from': 'alice@example.test',
        'subject': 'Signed',
        'body': 'hi',
        'bodyLinks': const [],
        'receivedAt': '2026-11-29T00:00:00Z',
        'seen': true,
        'security': {
          'signed': 'smime',
          'encrypted': null,
          'verified': status == 'verified' || status == 'autocrypt',
          'signature': {
            'status': status == 'autocrypt' ? 'verified' : status,
            'signer': 'alice@example.test',
            'keySource': status == 'autocrypt' ? 'autocrypt' : 'certificate',
          },
        },
      });
      await tester.pumpWidget(ProviderScope(
        overrides: [messageProvider.overrideWith((ref, request) async => detail)],
        child: const MaterialApp(home: MessagePage(messageId: '1', accountId: 'a1')),
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining(text), findsOneWidget);
    });
  }

  testWidgets('an encrypted message without a readable body says why',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> show(String body) async {
      final detail = MessageDetail.fromJson({
        'id': '1',
        'from': 'alice@example.test',
        'subject': 'Encrypted',
        'body': body,
        'bodyLinks': const [],
        'receivedAt': '2026-11-29T00:00:00Z',
        'seen': true,
        'security': {'signed': null, 'encrypted': 'smime', 'verified': false},
      });
      await tester.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [messageProvider.overrideWith((ref, request) async => detail)],
        child: const MaterialApp(home: MessagePage(messageId: '1', accountId: 'a1')),
      ));
      await tester.pumpAndSettle();
    }

    await show('');
    expect(find.textContaining('암호화된 메일이라 이 앱에서는 아직 읽을 수 없습니다'), findsOneWidget);
    expect(find.textContaining('암호화된 메일 · 복호화는 아직 지원하지 않습니다'), findsOneWidget);
    // A readable body (say, an unencrypted part) is shown as usual.
    await show('plain part');
    expect(find.textContaining('아직 읽을 수 없습니다'), findsNothing);
    expect(find.textContaining('plain part'), findsOneWidget);
  });
}
