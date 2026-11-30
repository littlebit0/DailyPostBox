import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:daily_postbox/features/accounts/account_providers.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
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

class _RecordingSearchApi extends MailApiClient {
  _RecordingSearchApi({this.error}) : super(baseUrl: 'http://127.0.0.1:1');

  final Object? error;
  final queries = <String>[];

  @override
  Future<List<MailSummary>> searchAccountMessages(
    String accountId,
    String query,
  ) async {
    queries.add(query);
    if (error != null) throw error!;
    return const [];
  }
}

Finder get _searchField => find.descendant(
      of: find.byType(Scaffold).last,
      matching: find.byType(TextField),
    );

Future<void> _openMailbox(
  WidgetTester tester,
  MailApiClient api, {
  List<String> recent = const [],
}) async {
  await tester.binding.setSurfaceSize(const Size(1200, 800));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        mailApiClientProvider.overrideWithValue(api),
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        accountMessagesProvider.overrideWith((ref, id) async => const []),
        initialRecentSearchesProvider.overrideWithValue(recent),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text(_account.emailAddress).first);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test(
      'recent searches keep the newest first, without duplicates, up to the limit',
      () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final recent = container.read(recentSearchesProvider.notifier);
    for (var i = 0; i < maxRecentSearches + 2; i++) {
      await recent.add('q$i');
    }
    await recent.add('q5');
    final state = container.read(recentSearchesProvider);
    expect(state.first, 'q5');
    expect(state.length, maxRecentSearches);
    expect(state.where((item) => item == 'q5').length, 1);
    expect(await loadRecentSearches(), state);

    await recent.clear();
    expect(await loadRecentSearches(), isEmpty);
  });

  testWidgets('a search is remembered and offered again from the empty field',
      (tester) async {
    final api = _RecordingSearchApi();
    await _openMailbox(tester, api, recent: const ['from:boss']);

    // Chips appear only while the empty field has focus.
    expect(find.widgetWithText(ActionChip, 'from:boss'), findsNothing);
    await tester.tap(_searchField.first);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(ActionChip, 'from:boss'), findsOneWidget);

    await tester.tap(find.widgetWithText(ActionChip, 'from:boss'));
    await tester.pumpAndSettle();
    expect(api.queries, ['from:boss']);

    await tester.enterText(_searchField.first, 'has:attachment');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(await loadRecentSearches(), ['has:attachment', 'from:boss']);
  });

  testWidgets('the ? button lists the search filters', (tester) async {
    await _openMailbox(tester, _RecordingSearchApi());
    await tester.tap(find.byTooltip('검색 조건'));
    await tester.pumpAndSettle();
    expect(find.text('has:attachment'), findsOneWidget);
    expect(find.text('is:unread'), findsOneWidget);
    expect(find.text('body:'), findsOneWidget);
  });

  testWidgets('a server that cannot search Korean says so', (tester) async {
    final api = _RecordingSearchApi(
      error: DioException(
        requestOptions: RequestOptions(),
        response: Response(
          requestOptions: RequestOptions(),
          statusCode: 400,
          data: {'code': 'bad_charset'},
        ),
      ),
    );
    await _openMailbox(tester, api);
    await tester.enterText(_searchField.first, '회의');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    expect(find.textContaining('한글 검색을 지원하지 않습니다'), findsOneWidget);
  });
}
