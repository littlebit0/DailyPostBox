import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/compose_page.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';
import 'package:daily_postbox/services/offline_queue.dart';

DioException _offline() => DioException.connectionError(
      requestOptions: RequestOptions(),
      reason: 'down',
    );

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  bool online = false;
  Completer<void>? holdOutcome;
  bool refuse = false;
  String outcome = 'sent';
  int flagStatus = 200;
  final uidValidities = <String?>[];
  Completer<void>? holdSend;
  Completer<void>? failAfter;
  final sent = <String>[];
  final keys = <String?>[];
  final followUps = <int?>[];
  final bccs = <List<String>>[];
  final flags = <bool?>[];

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
    if (failAfter != null) {
      await failAfter!.future;
      throw _offline();
    }
    if (!online) throw _offline();
    if (refuse) {
      throw DioException(
        requestOptions: RequestOptions(),
        response: Response(requestOptions: RequestOptions(), statusCode: 400),
        type: DioExceptionType.badResponse,
      );
    }
    await holdSend?.future;
    sent.add(subject);
    keys.add(idempotencyKey);
    followUps.add(followUpDays);
    bccs.add(bcc);
    return const SendReceipt('s1', Duration.zero);
  }

  @override
  Future<SendOutcome> fetchSendOutcome(String id) async {
    await holdOutcome?.future;
    return SendOutcome(status: outcome, error: outcome == 'failed' ? 'SMTP auth' : null);
  }

  @override
  Future<void> setMessageFlags({
    required String accountId,
    required String messageId,
    bool? seen,
    bool? flagged,
    String? mailbox,
    String? uidValidity,
  }) async {
    if (!online) throw _offline();
    uidValidities.add(uidValidity);
    if (flagStatus != 200) {
      throw DioException(
        requestOptions: RequestOptions(),
        response: Response(requestOptions: RequestOptions(), statusCode: flagStatus),
        type: DioExceptionType.badResponse,
      );
    }
    flags.add(seen);
  }
}

const _draft = ComposeDraft(
    accountId: 'a1', to: 'x@example.com', subject: 'Hi', body: 'b');

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('offline_queue'));
  tearDown(() => dir.deleteSync(recursive: true));

  ProviderContainer containerWith(File file) => ProviderContainer(
        overrides: [
          offlineQueueProvider
              .overrideWith(() => OfflineQueue(() async => file))
        ],
      );

  test('queued mail and flag changes survive a restart and go out once online',
      () async {
    final file = File('${dir.path}/offline-queue.json');
    final first = containerWith(file);
    await first.read(offlineQueueProvider.notifier).queueMail(_draft);
    await first.read(offlineQueueProvider.notifier).queueFlags(
          const PendingFlagChange(accountId: 'a1', messageId: '9', seen: true),
        );
    first.dispose();

    final second = containerWith(file);
    addTearDown(second.dispose);
    final queue = second.read(offlineQueueProvider.notifier);
    await queue.ensureLoaded();
    final api = _Api();
    await queue.flush(api); // still offline: nothing lost
    expect(second.read(offlineQueueProvider).outbox.length, 1);
    expect(second.read(offlineQueueProvider).flags.length, 1);

    api.online = true;
    await queue.flush(api);
    expect(api.flags, [true]);
    expect(api.sent, ['Hi']);
    expect(second.read(offlineQueueProvider).outbox, isEmpty);
    expect(second.read(offlineQueueProvider).flags, isEmpty);
  });

  test('a queued mail keeps its no-reply reminder and Bcc across a restart', () async {
    final file = File('${dir.path}/offline-queue.json');
    final first = containerWith(file);
    await first.read(offlineQueueProvider.notifier).queueMail(const ComposeDraft(
          accountId: 'a1',
          to: 'b@example.com',
          subject: 'Hi',
          body: 'hello',
          followUpDays: 3,
          bcc: 'hidden@example.com',
        ));
    first.dispose();

    final second = containerWith(file);
    addTearDown(second.dispose);
    final queue = second.read(offlineQueueProvider.notifier);
    await queue.ensureLoaded();
    final api = _Api()..online = true;
    await queue.flush(api);
    expect(api.followUps, [3]);
    expect(api.bccs, [
      ['hidden@example.com']
    ]);
  });

  test('mail the server refuses stays in the outbox with its reason', () async {
    final container = containerWith(File('${dir.path}/q.json'));
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await queue.queueMail(_draft);
    final api = _Api()
      ..online = true
      ..refuse = true;
    await queue.flush(api);
    final item = container.read(offlineQueueProvider).outbox.single;
    expect(item.error, isNotNull);
    // A refused item is not retried by itself.
    api.refuse = false;
    await queue.flush(api);
    expect(api.sent, isEmpty);
  });

  testWidgets(
      'sending offline puts the mail in the outbox and closes the composer',
      (tester) async {
    final api = _Api();
    final file = File('${dir.path}/w.json');
    const account = MailAccountSummary(
      id: 'a1',
      providerId: 'naver',
      emailAddress: 'me@example.com',
      incomingProtocol: 'imap',
      authMode: 'app-password',
      syncStatus: 'idle',
      syncError: null,
      initialSync: InitialSyncOption.recommended,
      lastSyncedAtLabel: 'now',
    );
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mailApiClientProvider.overrideWithValue(api),
          offlineQueueProvider
              .overrideWith(() => OfflineQueue(() async => file)),
          accountsProvider.overrideWith((ref) async => const [account]),
          providersProvider.overrideWith((ref) async => const []),
          composeAccountsProvider.overrideWith((ref) async => const [account]),
          accountMessagesProvider.overrideWith((ref, id) async => const []),
        ],
        child: const DailyPostBoxApp(),
      ),
    );
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    container.read(appRouterProvider).go('/accounts/a1/compose');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'x@example.com');
    await tester.tap(find.byTooltip('보내기'));
    // The queue writes a real file: let real I/O run between frames.
    for (var i = 0;
        i < 20 && find.byType(ComposePage).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await tester.pump(const Duration(seconds: 5));
    expect(find.byType(ComposePage), findsNothing);
    expect(container.read(offlineQueueProvider).outbox.single.draft.to,
        'x@example.com');
    expect(find.text('보낼 편지함 1통'), findsOneWidget);
  });

  testWidgets('edits made while a send is in flight do not reach the outbox copy',
      (tester) async {
    final api = _Api()..failAfter = Completer<void>();
    final file = File('${dir.path}/w2.json');
    const account = MailAccountSummary(
      id: 'a1',
      providerId: 'naver',
      emailAddress: 'me@example.com',
      incomingProtocol: 'imap',
      authMode: 'app-password',
      syncStatus: 'idle',
      syncError: null,
      initialSync: InitialSyncOption.recommended,
      lastSyncedAtLabel: 'now',
    );
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mailApiClientProvider.overrideWithValue(api),
          offlineQueueProvider
              .overrideWith(() => OfflineQueue(() async => file)),
          accountsProvider.overrideWith((ref) async => const [account]),
          providersProvider.overrideWith((ref) async => const []),
          composeAccountsProvider.overrideWith((ref) async => const [account]),
          accountMessagesProvider.overrideWith((ref, id) async => const []),
        ],
        child: const DailyPostBoxApp(),
      ),
    );
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    container.read(appRouterProvider).go('/accounts/a1/compose');
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'x@example.com');
    await tester.enterText(find.byType(TextField).at(1), 'Original');
    await tester.tap(find.byTooltip('보내기'));
    await tester.pump();
    // Changed while the first attempt is still waiting.
    await tester.enterText(find.byType(TextField).at(1), 'Edited later');
    api.failAfter!.complete();
    for (var i = 0;
        i < 20 && find.byType(ComposePage).evaluate().isNotEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await tester.pump(const Duration(seconds: 5));
    expect(container.read(offlineQueueProvider).outbox.single.draft.subject,
        'Original');
  });

  test('SMTP refusing an accepted send keeps the draft with the reason', () async {
    final container = containerWith(File('${dir.path}/smtp.json'));
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await queue.queueMail(_draft);
    final api = _Api()
      ..online = true
      ..outcome = 'failed';
    await queue.flush(api);
    expect(container.read(offlineQueueProvider).outbox.single.error, 'SMTP auth');
  });

  test('overlapping flushes send once; a mail being sent cannot be removed', () async {
    final container = containerWith(File('${dir.path}/once.json'));
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    final item = await queue.queueMail(_draft);
    final api = _Api()
      ..online = true
      ..holdSend = Completer<void>();
    final first = queue.flush(api);
    final second = queue.flush(api);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(await queue.removeMail(item.id), isFalse);
    api.holdSend!.complete();
    await Future.wait([first, second]);
    expect(api.sent, ['Hi']);
  });

  test('a newer direct change supersedes a queued one; 5xx keeps the change', () async {
    final container = containerWith(File('${dir.path}/flags.json'));
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await queue.queueFlags(const PendingFlagChange(
        accountId: 'a1', messageId: '9', seen: true, flagged: true));
    await queue.supersede('a1', '9', flagged: true);
    final left = container.read(offlineQueueProvider).flags.single;
    expect(left.seen, isTrue);
    expect(left.flagged, isNull);

    final api = _Api()
      ..online = true
      ..flagStatus = 503;
    await queue.flush(api);
    expect(container.read(offlineQueueProvider).flags.length, 1);
    api.flagStatus = 404;
    await queue.flush(api);
    expect(container.read(offlineQueueProvider).flags, isEmpty);
  });

  test('a mail the server accepted is not sent again after a restart', () async {
    final file = File('${dir.path}/receipt.json');
    final first = containerWith(file);
    final queue = first.read(offlineQueueProvider.notifier);
    await queue.queueMail(_draft);
    final api = _Api()
      ..online = true
      ..holdOutcome = Completer<void>();
    unawaited(queue.flush(api));
    // Accepted, the app closes while the outcome is still unknown.
    while (first.read(offlineQueueProvider).outbox.single.receiptId == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // Wait for the write itself, not a fixed delay (slow CI disks).
    while (!(file.existsSync() && file.readAsStringSync().contains('receiptId'))) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    first.dispose();

    final second = containerWith(file);
    addTearDown(second.dispose);
    final again = _Api()..online = true;
    await second.read(offlineQueueProvider.notifier).flush(again);
    expect(again.sent, isEmpty);
    expect(second.read(offlineQueueProvider).outbox, isEmpty);
  });

  test('queued flag changes show on fetched messages until sent', () {
    const message = MailSummary(
      id: '9',
      sender: 's',
      subject: 'x',
      snippet: '',
      receivedAtLabel: 'now',
      unread: true,
    );
    const flags = [
      PendingFlagChange(accountId: 'a1', messageId: '9', seen: true),
      PendingFlagChange(accountId: 'a1', messageId: '9', flagged: true),
      PendingFlagChange(accountId: 'a2', messageId: '9', seen: false),
    ];
    final shown = withPendingFlags(const [message], flags, 'a1').single;
    expect(shown.unread, isFalse);
    expect(shown.flagged, isTrue);
    expect(withPendingFlags(const [message], flags, 'a3').single, same(message));

    // Only read/star change: a screened mail stays in screening.
    const screened = MailSummary(
      id: '9',
      sender: 's',
      subject: 'x',
      snippet: '',
      receivedAtLabel: 'now',
      unread: true,
      screening: true,
    );
    expect(withPendingFlags(const [screened], flags, 'a1').single.screening, isTrue);
    // A Sent copy with the same UID is another mail.
    const sentCopy = MailSummary(
      id: '9',
      sender: 's',
      subject: 'x',
      snippet: '',
      receivedAtLabel: 'now',
      unread: true,
      mailbox: 'Sent',
    );
    expect(withPendingFlags(const [sentCopy], flags, 'a1').single, same(sentCopy));
  });

  test('a queued mail keeps its idempotency key; an accepted one cannot be removed after a restart',
      () async {
    final file = File('${dir.path}/key.json');
    final first = containerWith(file);
    final queue = first.read(offlineQueueProvider.notifier);
    final item = await queue.queueMail(_draft, idempotencyKey: 'compose-key-1');
    final api = _Api()
      ..online = true
      ..holdOutcome = Completer<void>();
    unawaited(queue.flush(api));
    while (first.read(offlineQueueProvider).outbox.single.receiptId == null) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // Wait for the write itself, not a fixed delay (slow CI disks).
    while (!(file.existsSync() && file.readAsStringSync().contains('receiptId'))) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(api.keys, ['compose-key-1']);
    first.dispose();

    final second = containerWith(file);
    addTearDown(second.dispose);
    final restored = second.read(offlineQueueProvider.notifier);
    await restored.ensureLoaded();
    expect(await restored.removeMail(item.id), isFalse);
    expect(second.read(offlineQueueProvider).outbox.single.idempotencyKey,
        'compose-key-1');
  });

  test('queueMail fails loudly when the outbox cannot be written', () async {
    final container = containerWith(File('/dev/null/offline-queue.json'));
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await expectLater(queue.queueMail(_draft), throwsA(isA<OutboxSaveError>()));
    expect(container.read(offlineQueueProvider).outbox, isEmpty);
  });

  test('queueFlags fails loudly and keeps nothing when it cannot be saved', () async {
    final container = containerWith(File('/dev/null/offline-queue.json'));
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await expectLater(
      queue.queueFlags(const PendingFlagChange(accountId: 'a1', messageId: '9', seen: true)),
      throwsA(isA<OutboxSaveError>()),
    );
    expect(container.read(offlineQueueProvider).flags, isEmpty);
  });

  test('a removal that cannot be saved keeps the mail and says so', () async {
    final dirPath = '${dir.path}/ro';
    Directory(dirPath).createSync();
    final file = File('$dirPath/q.json');
    final container = containerWith(file);
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    final item = await queue.queueMail(_draft);
    // The folder becomes read-only: the next write fails.
    await Process.run('chmod', ['555', dirPath]);
    addTearDown(() => Process.runSync('chmod', ['755', dirPath]));
    await expectLater(queue.removeMail(item.id), throwsA(isA<OutboxSaveError>()));
    expect(container.read(offlineQueueProvider).outbox.single.id, item.id);
  });

  test('a flag change failing upstream does not hold back outgoing mail', () async {
    final container = containerWith(File('${dir.path}/upstream.json'));
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await queue.queueFlags(
        const PendingFlagChange(accountId: 'a1', messageId: '9', seen: true));
    await queue.queueMail(_draft);
    final api = _Api()
      ..online = true
      ..flagStatus = 500;
    await queue.flush(api);
    expect(api.sent, ['Hi']);
    expect(container.read(offlineQueueProvider).flags.length, 1);
  });

  test('a failed removal puts back only that mail, keeping mail queued meanwhile',
      () async {
    final file = File('${dir.path}/partial.json');
    var calls = 0;
    // 1: load, 2: first queueMail, 3: the removal (fails), 4: second queueMail.
    final container = ProviderContainer(overrides: [
      offlineQueueProvider.overrideWith(() => OfflineQueue(() async {
            calls++;
            if (calls == 3) throw const FileSystemException('disk full');
            return file;
          })),
    ]);
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    final first = await queue.queueMail(_draft);
    final removal = queue.removeMail(first.id);
    final second = queue.queueMail(_draft);
    await expectLater(removal, throwsA(isA<OutboxSaveError>()));
    final kept = await second;
    expect(container.read(offlineQueueProvider).outbox.map((item) => item.id),
        unorderedEquals([first.id, kept.id]));
  });

  test('a queued mail is not sent before it is on disk', () async {
    final file = File('${dir.path}/unsaved.json');
    final gate = Completer<void>();
    var calls = 0;
    final container = ProviderContainer(overrides: [
      offlineQueueProvider.overrideWith(() => OfflineQueue(() async {
            calls++;
            // 1: load. 2: the queueMail save waits, then fails.
            if (calls == 2) {
              await gate.future;
              throw const FileSystemException('disk full');
            }
            return file;
          })),
    ]);
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await queue.ensureLoaded();
    final queued = queue.queueMail(_draft);
    await Future<void>.delayed(Duration.zero);
    final api = _Api()..online = true;
    await queue.flush(api);
    expect(api.sent, isEmpty);
    gate.complete();
    await expectLater(queued, throwsA(isA<OutboxSaveError>()));
  });

  test('another save never writes a mail whose own save fails', () async {
    final file = File('${dir.path}/other-save.json');
    final gate = Completer<void>();
    var calls = 0;
    // 1: load. 2: a flag change's save, held until the mail is queued.
    // 3: the mail's own save, which fails.
    final container = ProviderContainer(overrides: [
      offlineQueueProvider.overrideWith(() => OfflineQueue(() async {
            calls++;
            if (calls == 2) await gate.future;
            if (calls == 3) throw const FileSystemException('disk full');
            return file;
          })),
    ]);
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await queue.ensureLoaded();
    final flags = queue.queueFlags(
        const PendingFlagChange(accountId: 'a1', messageId: '9', seen: true));
    await Future<void>.delayed(Duration.zero);
    final mail = queue.queueMail(_draft);
    await Future<void>.delayed(Duration.zero);
    gate.complete();
    await flags;
    await expectLater(mail, throwsA(isA<OutboxSaveError>()));
    expect(file.readAsStringSync(), isNot(contains('"subject":"Hi"')));
  });

  test('another save never writes a flag change whose own save fails', () async {
    final file = File('${dir.path}/other-flag-save.json');
    final gate = Completer<void>();
    var calls = 0;
    // 1: load. 2: a mail's save, held until the flag change is queued.
    // 3: the flag change's own save, which fails.
    final container = ProviderContainer(overrides: [
      offlineQueueProvider.overrideWith(() => OfflineQueue(() async {
            calls++;
            if (calls == 2) await gate.future;
            if (calls == 3) throw const FileSystemException('disk full');
            return file;
          })),
    ]);
    addTearDown(container.dispose);
    final queue = container.read(offlineQueueProvider.notifier);
    await queue.ensureLoaded();
    final mail = queue.queueMail(_draft);
    await Future<void>.delayed(Duration.zero);
    final flags = queue.queueFlags(
        const PendingFlagChange(accountId: 'a1', messageId: '9', seen: true));
    await Future<void>.delayed(Duration.zero);
    final api = _Api()..online = true;
    await queue.flush(api);
    expect(api.flags, isEmpty);
    gate.complete();
    await mail;
    await expectLater(flags, throwsA(isA<OutboxSaveError>()));
    final saved = jsonDecode(file.readAsStringSync()) as Map;
    expect(saved['flags'], isEmpty);
    expect(container.read(offlineQueueProvider).flags, isEmpty);
  });

  test('a queued flag change carries its UIDVALIDITY; a refused replay is dropped', () async {
    final file = File('${dir.path}/uidvalidity.json');
    final first = containerWith(file);
    await first.read(offlineQueueProvider.notifier).queueFlags(const PendingFlagChange(
        accountId: 'a1', messageId: '9', seen: true, uidValidity: '100'));
    first.dispose();

    final second = containerWith(file);
    addTearDown(second.dispose);
    final queue = second.read(offlineQueueProvider.notifier);
    await queue.ensureLoaded();
    // The server answers 409 when the inbox was renumbered meanwhile.
    final api = _Api()
      ..online = true
      ..flagStatus = 409;
    await queue.flush(api);
    expect(api.uidValidities, ['100']);
    expect(second.read(offlineQueueProvider).flags, isEmpty);
  });
}
