import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
import 'package:daily_postbox/features/message/recipient_field.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';
import 'package:daily_postbox/services/mail_crypto/contact_keys.dart';
import 'package:daily_postbox/services/mail_crypto/mail_keys.dart';

// TEST-ONLY S/MIME key (password "test-only-pass") from test/fixtures/mail_crypto.
final _aliceKey = smimeKeyFromPkcs12(
    File('test/fixtures/mail_crypto/test-only-alice-aes.p12').readAsBytesSync(), 'test-only-pass');

const _account = MailAccountSummary(
  id: 'account-1',
  providerId: 'naver',
  emailAddress: 'alice@example.test',
  incomingProtocol: 'imap',
  authMode: 'app-password',
  syncStatus: 'idle',
  syncError: null,
  initialSync: InitialSyncOption.recommended,
  lastSyncedAtLabel: 'now',
);

class _Api extends MailApiClient {
  _Api({this.offline = false}) : super(baseUrl: 'http://127.0.0.1:1');

  final bool offline;
  final plain = <String>[];
  final raw = <({Uint8List raw, List<String> bcc})>[];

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
    String? idempotencyKey,
    int? followUpDays,
    List<ComposeAttachment> attachments = const [],
  }) async {
    plain.add(body);
    return const SendReceipt('plain', Duration.zero);
  }

  @override
  Future<SendReceipt> sendRawMail({
    required String accountId,
    required Uint8List raw,
    required List<String> to,
    required String subject,
    int delaySeconds = 5,
    List<String> cc = const [],
    List<String> bcc = const [],
    String? inReplyTo,
    List<String> references = const [],
    String? idempotencyKey,
    int? followUpDays,
  }) async {
    if (offline) {
      throw DioException.connectionError(
          requestOptions: RequestOptions(path: '/mail/send-raw'), reason: 'offline');
    }
    this.raw.add((raw: raw, bcc: bcc));
    return const SendReceipt('raw', Duration.zero);
  }

  @override
  Future<SendOutcome> fetchSendOutcome(String id) async => const SendOutcome(status: 'sent');
}

class _Keys extends MailKeysController {
  _Keys(this.keys);
  final List<MailKey> keys;
  @override
  Future<List<MailKey>> build() async => keys;
}

class _Contacts extends ContactKeysController {
  @override
  Future<List<ContactKey>> build() async => const [];
}

Future<_Api> _open(WidgetTester tester, {List<MailKey>? keys, bool offline = false}) async {
  final api = _Api(offline: offline);
  await tester.binding.setSurfaceSize(const Size(1200, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(ProviderScope(
    overrides: [
      mailApiClientProvider.overrideWithValue(api),
      accountsProvider.overrideWith((ref) async => const [_account]),
      providersProvider.overrideWith((ref) async => const []),
      composeAccountsProvider.overrideWith((ref) async => const [_account]),
      accountMessagesProvider.overrideWith((ref, id) async => const []),
      mailKeysProvider.overrideWith(() => _Keys(keys ?? [_aliceKey])),
      contactKeysProvider.overrideWith(_Contacts.new),
    ],
    child: const DailyPostBoxApp(),
  ));
  await tester.pumpAndSettle();
  ProviderScope.containerOf(tester.element(find.byType(MaterialApp)))
      .read(appRouterProvider)
      .go('/accounts/account-1/compose');
  await tester.pumpAndSettle();
  await tester.enterText(
      find.descendant(of: find.byType(RecipientField), matching: find.byType(TextField)).first,
      'bob@example.test, ');
  await tester.enterText(find.widgetWithText(TextField, '제목'), '보안');
  return api;
}

/// Taps send and lets the off-UI build (a real isolate) finish.
Future<void> _sendAndWait(WidgetTester tester, bool Function() done) async {
  await tester.tap(find.byTooltip('보내기'));
  for (var i = 0; i < 100 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('no key for the account: no sign or encrypt switches', (tester) async {
    await _open(tester, keys: const []);
    expect(find.text('서명'), findsNothing);
    expect(find.text('암호화'), findsNothing);
  });

  testWidgets('signed mail is built on the device and sent as raw MIME', (tester) async {
    final api = await _open(tester);
    expect(find.textContaining('S/MIME 키 · alice@example.test'), findsOneWidget);
    await tester.tap(find.text('서명'));
    await tester.pump();
    await _sendAndWait(tester, () => api.raw.isNotEmpty);
    expect(api.plain, isEmpty);
    final text = latin1.decode(api.raw.single.raw);
    expect(text, contains('multipart/signed; protocol="application/pkcs7-signature"; micalg=sha-256'));
    expect(text, contains('From: alice@example.test'));
    expect(find.byType(ComposePage), findsNothing);
    // Let the post-send outcome poll finish so no timer is left pending.
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('encryption names the recipients without a key and keeps the draft', (tester) async {
    final api = await _open(tester);
    await tester.tap(find.text('암호화'));
    await tester.pump();
    await _sendAndWait(tester, () => find.textContaining('bob@example.test.').evaluate().isNotEmpty);
    expect(find.textContaining('공개 키(인증서)가 이 기기에 없어 암호화할 수 없습니다: bob@example.test'), findsOneWidget);
    expect(api.raw, isEmpty);
    expect(api.plain, isEmpty);
    expect(find.byType(ComposePage), findsOneWidget);
  });

  testWidgets('signed mail cannot be scheduled', (tester) async {
    await _open(tester);
    await tester.tap(find.text('서명'));
    await tester.pump();
    await tester.tap(find.byTooltip('나중에 보내기'));
    await tester.pumpAndSettle();
    expect(find.textContaining('서명·암호화 메일은 예약할 수 없습니다'), findsOneWidget);
    expect(find.byType(ComposePage), findsOneWidget);
  });

  testWidgets('offline signed mail stays in the composer, not the plain outbox', (tester) async {
    final api = await _open(tester, offline: true);
    await tester.tap(find.text('서명'));
    await tester.pump();
    await _sendAndWait(tester, () => find.textContaining('보낼 편지함에 넣지 않으니').evaluate().isNotEmpty);
    expect(find.textContaining('보낼 편지함에 넣지 않으니'), findsOneWidget);
    expect(api.plain, isEmpty);
    expect(find.byType(ComposePage), findsOneWidget);
  });
}
