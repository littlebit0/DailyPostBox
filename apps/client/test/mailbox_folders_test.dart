import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/core/i18n/language_controller.dart';
import 'package:daily_postbox/features/accounts/account_providers.dart';
import 'package:daily_postbox/features/accounts/folder_page.dart';
import 'package:daily_postbox/features/message/message_page.dart';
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

const _folders = [
  MailboxSummary(path: 'INBOX', name: 'INBOX', role: 'inbox'),
  MailboxSummary(path: 'Sent Messages', name: 'Sent Messages', role: 'sent'),
  MailboxSummary(
      path: 'Deleted Messages', name: 'Deleted Messages', role: 'trash'),
  MailboxSummary(path: 'Work/2026', name: '2026'),
];

const _summary = MailSummary(
  id: '9',
  sender: 'friend@example.com',
  subject: 'Old report',
  snippet: '',
  receivedAtLabel: 'now',
  unread: false,
);

class _MoveApi extends MailApiClient {
  _MoveApi({this.error}) : super(baseUrl: 'http://127.0.0.1:1');

  final Object? error;
  final moves = <({String action, String? mailbox, String? destination})>[];
  final flagCalls = <bool?>[];

  @override
  Future<String?> moveMessage({
    required String accountId,
    required String messageId,
    required String action,
    String? mailbox,
    String? destination,
  }) async {
    moves.add((action: action, mailbox: mailbox, destination: destination));
    if (error != null) throw error!;
    return switch (action) {
      'archive' => 'Archive',
      'trash' => 'Deleted Messages',
      'move' => destination,
      _ => null,
    };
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
    flagCalls.add(seen);
  }
}

MessageDetail _detail({bool seen = true}) => MessageDetail(
      id: '9',
      sender: 'friend@example.com',
      subject: 'Old report',
      body: 'Hello',
      links: const [],
      receivedAtLabel: 'now',
      seen: seen,
    );

Future<ProviderContainer> _open(
  WidgetTester tester,
  _MoveApi api,
  String location, {
  bool markReadOnOpen = true,
  List<MessageRequest>? requests,
  List<MailSummary> folderItems = const [_summary],
}) async {
  await tester.binding.setSurfaceSize(const Size(1400, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        accountsProvider.overrideWith((ref) async => const [_account]),
        accountMessagesProvider.overrideWith((ref, id) async => const []),
        mailboxesProvider.overrideWith((ref, id) async => _folders),
        folderMessagesProvider
            .overrideWith((ref, key) async => folderItems),
        initialMarkReadOnOpenProvider.overrideWithValue(markReadOnOpen),
        messageProvider.overrideWith((ref, request) async {
          requests?.add(request);
          return _detail(seen: false);
        }),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
  await tester.pumpAndSettle();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  container.read(appRouterProvider).go(location);
  await tester.pumpAndSettle();
  return container;
}

class _JsonAdapter implements HttpClientAdapter {
  _JsonAdapter(this.body);

  final Object body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      ResponseBody.fromString(jsonEncode(body), 200, headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      });

  @override
  void close({bool force = false}) {}
}

void main() {
  test('a failed forward from another folder keeps that folder for the retry',
      () async {
    final dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:1'))
      ..httpClientAdapter = _JsonAdapter({
        'status': 'failed',
        'draft': {
          'accountId': 'a1',
          'to': ['x@example.com'],
          'subject': 'Fwd: hi',
          'text': '',
          'forwardOf': {
            'messageId': '7',
            'parts': [],
            'includeOriginal': true,
            'mailbox': 'Work',
          },
        },
      });
    final outcome =
        await MailApiClient(baseUrl: 'http://127.0.0.1:1', dio: dio)
            .fetchSendOutcome('s1');
    expect(outcome.draft?.forwardOf?.mailbox, 'Work');
  });

  test('folder and message locations keep the mailbox in the query', () {
    expect(
      folderLocation('a1', 'Work/2026'),
      '/accounts/a1/folder?mailbox=Work%2F2026',
    );
    expect(
      messageLocation('a1', '9', 'Sent Messages'),
      '/accounts/a1/messages/9?mailbox=Sent+Messages',
    );
    // INBOX mail is the stored copy: no query, so it stays cacheable offline.
    expect(messageLocation('a1', '9', 'INBOX'), '/accounts/a1/messages/9');
    expect(MailApiClient.mailboxQuery('inbox'), isNull);
  });

  test('known folders use the app name for their role', () {
    final ko = AppStrings(AppLanguage.korean);
    final en = AppStrings(AppLanguage.english);
    expect(ko.mailboxLabel(_folders[2]), '휴지통');
    expect(en.mailboxLabel(_folders[1]), 'Sent');
    expect(en.mailboxLabel(_folders[3]), '2026');
    expect(
      MailboxSummary.fromJson({'path': 'Spam', 'name': 'Spam', 'role': 'junk'})
          .role,
      'junk',
    );
  });

  testWidgets(
      'the open account lists its folders; a folder message opens from that folder',
      (tester) async {
    final requests = <MessageRequest>[];
    await _open(tester, _MoveApi(), '/accounts/account-1/mail',
        requests: requests);

    expect(find.text('보낸편지함'), findsOneWidget);
    expect(find.text('휴지통'), findsOneWidget);
    expect(find.text('2026'), findsOneWidget);

    await tester.tap(find.text('2026'));
    await tester.pumpAndSettle();
    expect(find.byType(FolderPage), findsOneWidget);

    await tester.tap(find.text('Old report'));
    await tester.pumpAndSettle();
    final page = tester.widget<MessagePage>(find.byType(MessagePage));
    expect(page.mailbox, 'Work/2026');
    expect(requests.last.mailbox, 'Work/2026');
  });

  testWidgets('mail a rule moved before screening is labelled in the folder',
      (tester) async {
    await _open(
      tester,
      _MoveApi(),
      folderLocation('account-1', 'Work/2026'),
      folderItems: const [
        MailSummary(
          id: '9',
          sender: 'new@example.com',
          subject: 'Hello',
          snippet: '',
          receivedAtLabel: 'now',
          unread: true,
          screening: true,
        ),
      ],
    );
    expect(find.text('심사 대기'), findsOneWidget);
  });

  testWidgets('folder mail is read from the server again on every open',
      (tester) async {
    final requests = <MessageRequest>[];
    final container = await _open(
      tester,
      _MoveApi(),
      '/accounts/account-1/messages/9?mailbox=Work%2F2026',
      requests: requests,
      // No auto read: that would refetch the detail by itself.
      markReadOnOpen: false,
    );
    int folderReads() => requests.where((r) => r.mailbox == 'Work/2026').length;
    final firstOpen = folderReads();
    container.read(appRouterProvider).go(folderLocation('account-1', 'Work/2026'));
    await tester.pumpAndSettle();
    container
        .read(appRouterProvider)
        .go(messageLocation('account-1', '9', 'Work/2026'));
    await tester.pumpAndSettle();
    // Reopening reads again instead of showing the first read.
    expect(folderReads(), greaterThan(firstOpen));
  });

  testWidgets('archive moves the message on the server and returns to the list',
      (tester) async {
    final api = _MoveApi();
    await _open(tester, api, '/accounts/account-1/messages/9');

    await tester.tap(find.byTooltip('보관'));
    await tester.pumpAndSettle();
    expect(api.moves.single.action, 'archive');
    expect(api.moves.single.mailbox, isNull);
    expect(find.byType(MessagePage), findsNothing);
    expect(find.text('Archive(으)로 옮겼습니다.'), findsOneWidget);
  });

  testWidgets('a missing archive folder explains how to pick one',
      (tester) async {
    final api = _MoveApi(
      error: DioException(
        requestOptions: RequestOptions(),
        response: Response(
          requestOptions: RequestOptions(),
          statusCode: 409,
          data: {'code': 'no_mailbox'},
        ),
      ),
    );
    await _open(tester, api, '/accounts/account-1/messages/9');

    await tester.tap(find.byTooltip('보관'));
    await tester.pumpAndSettle();
    expect(find.textContaining('보관함을 찾지 못했습니다'), findsOneWidget);
    expect(find.byType(MessagePage), findsOneWidget);
  });

  testWidgets(
      'in the trash, delete forever asks first and cancel deletes nothing',
      (tester) async {
    final api = _MoveApi();
    await _open(
      tester,
      api,
      '/accounts/account-1/messages/9?mailbox=Deleted%20Messages',
    );

    expect(find.byTooltip('휴지통으로 이동'), findsNothing);
    await tester.tap(find.byTooltip('영구 삭제'));
    await tester.pumpAndSettle();
    expect(find.text('영구 삭제할까요?'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(api.moves, isEmpty);

    await tester.tap(find.byTooltip('영구 삭제'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '영구 삭제'));
    await tester.pumpAndSettle();
    expect(api.moves.single.action, 'delete');
    expect(api.moves.single.mailbox, 'Deleted Messages');
    expect(find.byType(FolderPage), findsOneWidget);
  });

  testWidgets('move to folder sends the chosen folder', (tester) async {
    final api = _MoveApi();
    await _open(tester, api, '/accounts/account-1/messages/9');

    await tester.tap(find.byTooltip('다른 메일함으로 이동'));
    await tester.pumpAndSettle();
    // The current folder (INBOX) is not offered.
    expect(find.widgetWithText(PopupMenuItem<String>, '받은편지함'), findsNothing);
    await tester.tap(find.widgetWithText(PopupMenuItem<String>, '2026'));
    await tester.pumpAndSettle();
    expect(api.moves.single.destination, 'Work/2026');
  });

  testWidgets(
      'with mark read on open turned off, opening leaves the message unread',
      (tester) async {
    final api = _MoveApi();
    await _open(tester, api, '/accounts/account-1/messages/9',
        markReadOnOpen: false);
    expect(api.flagCalls, isEmpty);
  });

  testWidgets(
      'with mark read on open on, opening an unread message marks it read',
      (tester) async {
    final api = _MoveApi();
    await _open(tester, api, '/accounts/account-1/messages/9');
    expect(api.flagCalls, [true]);
  });
}
