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
  bool refuse = false;
  final sent = <String>[];
  final flags = <bool?>[];

  @override
  Future<SendReceipt> sendMail({
    required String accountId,
    required List<String> to,
    required String subject,
    required String body,
    int delaySeconds = 5,
    List<String> cc = const [],
    String? inReplyTo,
    List<String> references = const [],
    ForwardOf? forwardOf,
  }) async {
    if (!online) throw _offline();
    if (refuse) {
      throw DioException(
        requestOptions: RequestOptions(),
        response: Response(requestOptions: RequestOptions(), statusCode: 400),
        type: DioExceptionType.badResponse,
      );
    }
    sent.add(subject);
    return const SendReceipt('s1', Duration.zero);
  }

  @override
  Future<SendOutcome> fetchSendOutcome(String id) async =>
      const SendOutcome(status: 'sent');

  @override
  Future<void> setMessageFlags({
    required String accountId,
    required String messageId,
    bool? seen,
    bool? flagged,
  }) async {
    if (!online) throw _offline();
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
}
