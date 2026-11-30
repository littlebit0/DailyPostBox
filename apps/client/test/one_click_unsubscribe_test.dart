import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/features/settings/mail_rules_section.dart';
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

class _Api extends MailApiClient {
  _Api() : super(baseUrl: 'http://127.0.0.1:1');

  final oneClicks = <bool>[];
  var ruleFetches = 0;

  @override
  Future<MailRules> fetchMailRules() async {
    ruleFetches += 1;
    return MailRules.fromJson(const {});
  }

  @override
  Future<void> unsubscribeOneClick({
    required String accountId,
    required String messageId,
    String? mailbox,
    bool autoArchive = false,
  }) async {
    oneClicks.add(autoArchive);
  }

  @override
  Future<List<MailboxSummary>> fetchMailboxes(String accountId) async => const [];
}

void main() {
  test('the browser path records the bare address, as the server keys it', () {
    expect(senderAddressOf('News <News@Shop.example>'), 'news@shop.example');
    expect(senderAddressOf('news@shop.example'), 'news@shop.example');
  });

  test('one-click support is read from the detail', () {
    final detail = MessageDetail.fromJson({
      'id': '9',
      'accountId': 'account-1',
      'unsubscribe': {'url': 'https://shop.example/u', 'oneClick': true},
    });
    expect(detail.unsubscribeOneClick, isTrue);
    expect(detail.canUnsubscribe, isTrue);
  });

  testWidgets('one-click asks first and lets later mail be archived', (tester) async {
    final api = _Api();
    await tester.binding.setSurfaceSize(const Size(1400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          mailApiClientProvider.overrideWithValue(api),
          accountsProvider.overrideWith((ref) async => const [_account]),
          providersProvider.overrideWith((ref) async => const []),
          messageProvider.overrideWith((ref, request) async => MessageDetail.fromJson({
                'id': '9',
                'accountId': 'account-1',
                'from': 'news@shop.example',
                'subject': 'Sale',
                'seen': true,
                'unsubscribe': {'url': 'https://shop.example/u', 'oneClick': true},
              })),
        ],
        child: const DailyPostBoxApp(),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
    container.read(appRouterProvider).go('/accounts/account-1/messages/9');
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '수신 거부').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('원클릭'), findsOneWidget);
    await tester.tap(find.text('이 보낸 사람의 이후 메일은 자동으로 보관'));
    await tester.pumpAndSettle();
    final rulesBefore = container.listen(mailRulesProvider, (_, __) {});
    await tester.pumpAndSettle();
    final fetchesBefore = api.ruleFetches;
    await tester.tap(find.widgetWithText(FilledButton, '수신 거부'));
    await tester.pumpAndSettle();
    expect(api.oneClicks, [true]);
    // Settings shows the newly recorded sender without a restart.
    expect(api.ruleFetches, fetchesBefore + 1);
    rulesBefore.close();
  });
}
