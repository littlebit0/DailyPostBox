import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/features/message/encrypted_message_body.dart';
import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/services/mail_crypto/mail_crypto_error.dart';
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

  testWidgets('an encrypted message is decrypted on the device, or says why not',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> show(String body, Future<String> Function() decrypt) async {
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
        overrides: [
          messageProvider.overrideWith((ref, request) async => detail),
          decryptedMailProvider.overrideWith((ref, request) {
            expect(request, (accountId: 'a1', messageId: '1', mailbox: null));
            return decrypt();
          }),
        ],
        child: const MaterialApp(home: MessagePage(messageId: '1', accountId: 'a1')),
      ));
      await tester.pumpAndSettle();
    }

    await show('', () async => '기기에서 연 본문');
    expect(find.textContaining('암호화된 메일 · 이 기기에 가져온 개인 키로 엽니다'), findsOneWidget);
    expect(find.text('기기에서 연 본문'), findsOneWidget);

    await show('', () async => throw const MailCryptoException(MailCryptoError.noKeys));
    expect(find.textContaining('이 메일을 열 개인 키가 이 기기에 없습니다'), findsOneWidget);
    expect(find.text('다시 시도'), findsOneWidget);

    await show('', () async => throw const MailCryptoException(MailCryptoError.noMatchingKey));
    expect(find.textContaining('받는 사람 키가 없습니다'), findsOneWidget);

    // A readable body (say, an unencrypted part) is shown as usual.
    await show('plain part', () async => fail('a readable body must not be decrypted'));
    expect(find.textContaining('이 기기에서 복호화'), findsNothing);
    expect(find.textContaining('plain part'), findsOneWidget);
  });
}
