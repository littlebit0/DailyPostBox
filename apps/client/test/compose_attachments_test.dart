import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/attachment_list.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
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

// 1x1 transparent PNG.
final _png = Uint8List.fromList(const [
  0x89,
  0x50,
  0x4E,
  0x47,
  0x0D,
  0x0A,
  0x1A,
  0x0A,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x48,
  0x44,
  0x52,
  0x00,
  0x00,
  0x00,
  0x01,
  0x00,
  0x00,
  0x00,
  0x01,
  0x08,
  0x06,
  0x00,
  0x00,
  0x00,
  0x1F,
  0x15,
  0xC4,
  0x89,
  0x00,
  0x00,
  0x00,
  0x0D,
  0x49,
  0x44,
  0x41,
  0x54,
  0x78,
  0x9C,
  0x63,
  0x00,
  0x01,
  0x00,
  0x00,
  0x05,
  0x00,
  0x01,
  0x0D,
  0x0A,
  0x2D,
  0xB4,
  0x00,
  0x00,
  0x00,
  0x00,
  0x49,
  0x45,
  0x4E,
  0x44,
  0xAE,
  0x42,
  0x60,
  0x82,
]);

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  final sentFiles = <List<String>>[];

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
    int? followUpDays,
    List<ComposeAttachment> attachments = const [],
    String? idempotencyKey,
  }) async {
    sentFiles.add([for (final file in attachments) file.filename]);
    return const SendReceipt('s1', Duration.zero);
  }

  @override
  Future<SendOutcome> fetchSendOutcome(String id) async =>
      const SendOutcome(status: 'sent');

  @override
  Future<Uint8List> fetchAttachmentBytes({
    required String accountId,
    required String messageId,
    required String part,
    String? mailbox,
  }) async =>
      _png;
}

ComposeAttachment _file(String name, int size) => ComposeAttachment(
      filename: name,
      contentType: 'application/octet-stream',
      bytes: Uint8List(size),
    );

Future<_Api> _compose(WidgetTester tester, ComposeDraft draft) async {
  final api = _Api();
  await tester.binding.setSurfaceSize(const Size(1200, 900));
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
  ProviderScope.containerOf(tester.element(find.byType(MaterialApp)))
      .read(appRouterProvider)
      .push('/compose/recover', extra: draft);
  await tester.pumpAndSettle();
  return api;
}

ComposeDraft _draft(List<ComposeAttachment> files,
        {List<String> missing = const []}) =>
    ComposeDraft(
      accountId: 'account-1',
      to: 'friend@example.com',
      subject: 'files',
      body: '',
      attachments: files,
      missingAttachments: missing,
    );

void main() {
  test('picked files over the 25 MB total are refused before reading them', () {
    const mb = 1024 * 1024;
    expect(acceptWithinLimit([10 * mb, 20 * mb, 5 * mb], 0, 25 * mb), [true, false, true]);
    expect(acceptWithinLimit([1 * mb], 25 * mb, 25 * mb), [false]);
    // The server takes at most 20 files.
    expect(acceptWithinLimit([1, 1, 1], 0, 25 * mb, slotsLeft: 2), [true, true, false]);
  });

  test('content type falls back to the file extension', () {
    expect(contentTypeForFilename('Report.PDF'), 'application/pdf');
    expect(contentTypeForFilename('photo.jpeg'), 'image/jpeg');
    expect(contentTypeForFilename('data.hwp'), 'application/octet-stream');
  });

  testWidgets('attached files are listed, removable and sent', (tester) async {
    final api = await _compose(
        tester, _draft([_file('a.txt', 10), _file('b.txt', 20)]));
    expect(find.text('첨부 2개 · 합계 30 B'), findsOneWidget);

    await tester.tap(find.byTooltip('b.txt 첨부 빼기').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('b.txt'), findsNothing);

    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpAndSettle();
    expect(api.sentFiles, [
      ['a.txt'],
    ]);
    // Let the outcome poll and snackbar timers finish.
    await tester.pump(const Duration(minutes: 1));
  });

  testWidgets('over the provider limit warns; over 25 MB blocks the send',
      (tester) async {
    final api =
        await _compose(tester, _draft([_file('big.bin', 11 * 1024 * 1024)]));
    // Naver's normal attachment limit is 10 MB.
    expect(find.textContaining('일반 첨부 한도(10 MB)'), findsOneWidget);

    final huge =
        await _compose(tester, _draft([_file('huge.bin', 26 * 1024 * 1024)]));
    expect(find.textContaining('보낼 수 없습니다'), findsOneWidget);
    await tester.tap(find.byTooltip('보내기'));
    await tester.pumpAndSettle();
    expect(huge.sentFiles, isEmpty);
    expect(api.sentFiles, isEmpty);
  });

  testWidgets('a failed draft without bytes asks to attach the files again',
      (tester) async {
    await _compose(tester, _draft(const [], missing: const ['contract.pdf']));
    expect(find.textContaining('다시 추가해야 합니다: contract.pdf'), findsOneWidget);
  });

  testWidgets('images preview in the app; other files open in the default app',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [mailApiClientProvider.overrideWithValue(_Api())],
        child: const MaterialApp(
          home: Scaffold(
            body: AttachmentList(
              accountId: 'account-1',
              messageId: '9',
              attachments: [
                MessageAttachment(
                    part: '2',
                    filename: 'photo.png',
                    contentType: 'image/png',
                    size: 67),
                MessageAttachment(
                    part: '3',
                    filename: 'a.pdf',
                    contentType: 'application/pdf',
                    size: 900),
              ],
            ),
          ),
        ),
      ),
    );
    expect(find.byTooltip('미리보기'), findsOneWidget);
    expect(find.byTooltip('기본 앱으로 열기'), findsOneWidget);
    // SVG is an image the codec cannot decode: it opens in the default app.
    expect(
      AttachmentList.canPreview(const MessageAttachment(
          part: '4', filename: 'logo.svg', contentType: 'image/svg+xml', size: 10)),
      isFalse,
    );

    await tester.tap(find.byTooltip('미리보기'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('photo.png'), findsNWidgets(2));
  });

  test('opened copies older than a day are removed, newer ones and others kept', () async {
    final temp = await Directory.systemTemp.createTemp('cleanup_test_');
    addTearDown(() => temp.delete(recursive: true));
    final old = await Directory('${temp.path}/${openedCopyPrefix}old').create();
    final fresh = await Directory('${temp.path}/${openedCopyPrefix}fresh').create();
    final other = await Directory('${temp.path}/something_else').create();
    await removeOldOpenedCopies(
      temp,
      maxAge: Duration.zero,
      now: DateTime.now().add(const Duration(seconds: 5)),
    );
    expect(old.existsSync(), isFalse);
    expect(fresh.existsSync(), isFalse);
    expect(other.existsSync(), isTrue);
    final kept = await Directory('${temp.path}/${openedCopyPrefix}kept').create();
    await removeOldOpenedCopies(temp);
    expect(kept.existsSync(), isTrue);
  });
}
