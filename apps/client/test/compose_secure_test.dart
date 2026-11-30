import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/failed_sends.dart';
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

  bool offline;
  bool failDelivery = false;
  final plain = <String>[];
  final raw = <({Uint8List raw, List<String> bcc})>[];
  final keys = <String?>[];
  final attempts = <Uint8List>[];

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
    keys.add(idempotencyKey);
    attempts.add(raw);
    if (offline) {
      throw DioException.connectionError(
          requestOptions: RequestOptions(path: '/mail/send-raw'), reason: 'offline');
    }
    this.raw.add((raw: raw, bcc: bcc));
    return const SendReceipt('raw', Duration.zero);
  }

  @override
  Future<SendOutcome> fetchSendOutcome(String id) async => failDelivery
      // The server's failed draft has no body and no security settings.
      ? const SendOutcome(
          status: 'failed',
          error: 'SMTP down',
          draft: ComposeDraft(accountId: 'account-1', to: 'bob@example.test', subject: '보안', body: ''))
      : const SendOutcome(status: 'sent');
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

Future<_Api> _open(WidgetTester tester,
    {List<MailKey>? keys, bool offline = false, ComposeDraft? recover}) async {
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
  final router = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)))
      .read(appRouterProvider);
  if (recover != null) {
    router.push('/compose/recover', extra: recover);
    await tester.pumpAndSettle();
    return api;
  }
  router.go('/accounts/account-1/compose');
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

  testWidgets('an unchanged retry after a lost answer reuses the key and the built mail', (tester) async {
    final api = await _open(tester, offline: true);
    await tester.tap(find.text('서명'));
    await tester.pump();
    await _sendAndWait(tester, () => api.attempts.isNotEmpty);
    api.offline = false;
    await _sendAndWait(tester, () => api.raw.isNotEmpty);
    expect(api.keys, hasLength(2));
    expect(api.keys[1], api.keys[0]);
    expect(identical(api.attempts[1], api.attempts[0]), isTrue);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a changed draft after a failed attempt gets a new key', (tester) async {
    final api = await _open(tester, offline: true);
    await tester.tap(find.text('서명'));
    await tester.pump();
    await _sendAndWait(tester, () => api.attempts.isNotEmpty);
    await tester.enterText(find.widgetWithText(TextField, '보안'), '보안 수정');
    api.offline = false;
    await _sendAndWait(tester, () => api.raw.isNotEmpty);
    expect(api.keys[1], isNot(api.keys[0]));
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a failed delivery keeps sign/encrypt and the key for the rewrite', (tester) async {
    final api = await _open(tester);
    api.failDelivery = true;
    await tester.tap(find.text('서명'));
    await tester.pump();
    await _sendAndWait(tester, () => api.raw.isNotEmpty);
    await tester.pump(const Duration(seconds: 10));
    final container = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    final failed = container.read(failedSendsProvider).single.draft;
    expect(failed.sign, isTrue);
    expect(failed.encrypt, isFalse);
    expect(failed.secureKeyId, _aliceKey.id);
    await tester.pumpAndSettle();
  });

  testWidgets('a recovered secure draft goes out signed and cannot be switched to plain', (tester) async {
    final api = await _open(tester,
        recover: ComposeDraft(
          accountId: 'account-1',
          to: 'bob@example.test',
          subject: '보안',
          body: '본문',
          sign: true,
          secureKeyId: _aliceKey.id,
        ));
    final chip = tester.widget<FilterChip>(find.widgetWithText(FilterChip, '서명'));
    expect(chip.selected, isTrue);
    expect(chip.onSelected, isNull);
    await _sendAndWait(tester, () => api.raw.isNotEmpty);
    expect(api.plain, isEmpty);
    expect(api.raw, hasLength(1));
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('a recovered secure draft without its key is not sent as plain mail', (tester) async {
    final api = await _open(tester,
        keys: const [],
        recover: const ComposeDraft(
          accountId: 'account-1',
          to: 'bob@example.test',
          subject: '보안',
          body: '본문',
          encrypt: true,
          secureKeyId: 'gone',
        ));
    expect(find.textContaining('보내는 계정의 키가 이 기기에 없습니다'), findsOneWidget);
    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpAndSettle();
    expect(api.plain, isEmpty);
    expect(api.raw, isEmpty);
    expect(find.byType(ComposePage), findsOneWidget);
  });
}
