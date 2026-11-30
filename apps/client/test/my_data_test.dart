import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

const _account = MailAccountSummary(
  id: 'a1',
  providerId: 'gmail',
  emailAddress: 'me@example.com',
  incomingProtocol: 'imap',
  authMode: 'oauth2',
  syncStatus: 'idle',
  syncError: null,
  initialSync: InitialSyncOption.recommended,
  lastSyncedAtLabel: 'now',
);

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  @override
  Future<StoredData> fetchStoredData(String accountId) async =>
      StoredData.fromJson(const {
        'credential': 'oauth2',
        'credentialStorage': 'development',
        'storedMessages': 12,
        'bodiesStored': false,
        'sentRecipients': 3,
        'snoozes': 1,
        'queuedSends': 0,
        'aiSummary': true,
      });
}

void main() {
  testWidgets('my data lists what the server keeps for each account',
      (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mailApiClientProvider.overrideWithValue(_Api()),
          accountsProvider.overrideWith((ref) async => const [_account]),
          providersProvider.overrideWith((ref) async => const []),
        ],
        child: const DailyPostBoxApp(),
      ),
    );
    await tester.pumpAndSettle();
    final container =
        ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    container.read(appRouterProvider).go('/settings');
    await tester.pumpAndSettle();
    await tester.tap(find.text('내 데이터'));
    await tester.pumpAndSettle();

    expect(find.text('me@example.com'), findsOneWidget);
    expect(find.textContaining('OAuth 토큰, 개발용 저장소에 암호화 없이 저장'),
        findsOneWidget);
    expect(find.textContaining('메일 요약 12통'), findsOneWidget);
    expect(find.textContaining('서버에 보관하지 않고'), findsOneWidget);
    expect(find.textContaining('보낸 주소 3개'), findsOneWidget);
    expect(find.textContaining('AI 요약'), findsOneWidget);
    expect(find.textContaining('AI 학습에 쓰지 않습니다'), findsOneWidget);
  });
}
