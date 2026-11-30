import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/features/message/privacy_settings.dart';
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

MessageDetail _detail({required bool images}) => MessageDetail(
      id: '9',
      sender: 'News <News@Example.com>',
      subject: 'Weekly',
      body: 'Hello',
      links: const [],
      receivedAtLabel: 'now',
      seen: true,
      html: '<p>Hello</p>',
      // The server counts remote images in both modes; only allowed ones are kept.
      remoteImageCount: 2,
      trackerCount: 1,
    );

Future<(ProviderContainer, List<bool>)> _open(
  WidgetTester tester, {
  Set<String> senders = const {},
}) async {
  final requests = <bool>[];
  await tester.binding.setSurfaceSize(const Size(1200, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        accountsProvider.overrideWith((ref) async => const [_account]),
        providersProvider.overrideWith((ref) async => const []),
        initialPrivacyPreferencesProvider
            .overrideWithValue((imageSenders: senders, cleanLinks: true)),
        messageProvider.overrideWith((ref, request) async {
          requests.add(request.remoteImages);
          return _detail(images: request.remoteImages);
        }),
      ],
      child: const DailyPostBoxApp(),
    ),
  );
  await tester.pumpAndSettle();
  final container =
      ProviderScope.containerOf(tester.element(find.byType(MaterialApp)));
  container.read(appRouterProvider).go('/accounts/account-1/messages/9');
  await tester.pumpAndSettle();
  return (container, requests);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('tracking parameters are removed, other parameters and fragments kept', () {
    expect(
      stripTrackingParams(Uri.parse(
          'https://shop.example/item?id=7&utm_source=news&utm_medium=email&fbclid=x#top')),
      Uri.parse('https://shop.example/item?id=7#top'),
    );
    expect(
      stripTrackingParams(Uri.parse('https://a.example/?utm_campaign=x&gclid=y')),
      Uri.parse('https://a.example/'),
    );
    final untouched = Uri.parse('https://a.example/p?q=utm');
    expect(stripTrackingParams(untouched), same(untouched));
    expect(stripTrackingParams(Uri.parse('mailto:a@b.c?subject=hi')).query,
        'subject=hi');
  });

  test('sender address is the bracketed part, lowercased', () {
    expect(senderAddress('News <News@Example.com>'), 'news@example.com');
    expect(senderAddress('plain@example.com'), 'plain@example.com');
  });

  testWidgets('always show remembers the sender and loads images',
      (tester) async {
    final (container, requests) = await _open(tester);
    expect(find.text('추적 픽셀 1개를 막았습니다'), findsOneWidget);
    expect(requests, [false]);

    await tester.tap(find.text('이 보낸 사람은 항상'));
    await tester.pumpAndSettle();
    expect(container.read(imageSendersProvider), {'news@example.com'});
    expect(requests.last, isTrue);
    expect((await loadPrivacyPreferences()).imageSenders, {'news@example.com'});
    expect(find.text('news@example.com의 이미지는 항상 표시합니다'), findsOneWidget);
  });

  testWidgets('a trusted sender opens with images; stop forgets the sender',
      (tester) async {
    final (container, requests) =
        await _open(tester, senders: const {'news@example.com'});
    expect(requests.last, isTrue);
    expect(find.text('이번만 보기'), findsNothing);

    await tester.tap(find.text('해제'));
    await tester.pumpAndSettle();
    expect(container.read(imageSendersProvider), isEmpty);
    expect(find.text('이번만 보기'), findsOneWidget);
  });
}
