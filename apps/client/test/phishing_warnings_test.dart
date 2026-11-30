import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/core/app_router.dart';
import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/features/message/html_message_body.dart';
import 'package:daily_postbox/features/message/link_guard.dart';
import 'package:daily_postbox/features/message/message_page.dart';
import 'package:daily_postbox/features/message/privacy_settings.dart';
import 'package:daily_postbox/main.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

void main() {
  test('link text naming another domain is a mismatch', () {
    expect(
        linkTextMismatch(
            'www.paypal.com', Uri.parse('https://evil.example/login')),
        isTrue);
    expect(
        linkTextMismatch('paypal.com', Uri.parse('https://www.paypal.com/x')),
        isFalse);
    expect(
        linkTextMismatch(
            'help.naver.com', Uri.parse('https://help.naver.com/a')),
        isFalse);
    expect(linkTextMismatch('naver.com', Uri.parse('https://mail.naver.com/a')),
        isFalse);
    // An invisible character inside the shown domain still counts.
    expect(
        linkTextMismatch(
            'paypal.\u200Bcom', Uri.parse('https://evil.example/login')),
        isTrue);
    // A huge label is checked quickly (only its start).
    final watch = Stopwatch()..start();
    expect(linkTextMismatch('a' * 200000, Uri.parse('https://evil.example')),
        isFalse);
    expect(watch.elapsedMilliseconds, lessThan(200));
    // Leading whitespace collapses as on screen; it cannot push the domain
    // past the checked length.
    expect(
        linkTextMismatch(
            '${' ' * 600}paypal.com', Uri.parse('https://evil.example')),
        isTrue);
    // A punycode top-level domain is matched whole.
    expect(
        linkTextMismatch(
            'https://example.xn--p1ai', Uri.parse('https://example.xn--p1ai/')),
        isFalse);
    expect(
        linkTextMismatch('example.xn--p1ai', Uri.parse('https://evil.example')),
        isTrue);
    // Plain words are not addresses.
    expect(linkTextMismatch('여기를 누르세요', Uri.parse('https://evil.example')),
        isFalse);
  });

  testWidgets('a misleading link shows its real address before opening',
      (tester) async {
    final opened = <Uri>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HtmlMessageBody(
          html:
              '<p><a href="https://evil.example/login">https://www.paypal.com</a></p>',
          linkLauncher: (uri) async {
            opened.add(uri);
            return true;
          },
        ),
      ),
    ));
    final link = find.textContaining('paypal', findRichText: true);
    await tester.tapAt(tester.getTopLeft(link) + const Offset(10, 8));
    await tester.pumpAndSettle();
    expect(find.text('링크 주소가 표시와 다릅니다'), findsOneWidget);
    expect(find.text('https://evil.example/login'), findsOneWidget);
    await tester.tap(find.text('취소'));
    await tester.pumpAndSettle();
    expect(opened, isEmpty);
  });

  testWidgets('image alt text shown as a link counts as its label',
      (tester) async {
    final opened = <Uri>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HtmlMessageBody(
          html:
              '<p><a href="https://evil.example/login"><img src="https://images.example/x.png" alt="paypal."><b>com</b></a></p>',
          linkLauncher: (uri) async {
            opened.add(uri);
            return true;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final link = find.textContaining('paypal.', findRichText: true);
    expect(link, findsWidgets);
    await tester.tapAt(tester.getTopLeft(link.first) + const Offset(10, 8));
    await tester.pumpAndSettle();
    expect(find.text('링크 주소가 표시와 다릅니다'), findsOneWidget);
    expect(opened, isEmpty);
  });

  testWidgets('a line break inside a link does not join words into its domain',
      (tester) async {
    final opened = <Uri>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: HtmlMessageBody(
          html: '<p><a href="https://visitpaypal.com">Visit<br>paypal.com</a></p>',
          linkLauncher: (uri) async {
            opened.add(uri);
            return true;
          },
        ),
      ),
    ));
    await tester.pumpAndSettle();
    final link = find.textContaining('Visit', findRichText: true);
    await tester.tapAt(tester.getTopLeft(link.first) + const Offset(10, 8));
    await tester.pumpAndSettle();
    expect(find.text('링크 주소가 표시와 다릅니다'), findsOneWidget);
    expect(opened, isEmpty);
  });

  testWidgets('a suspicious message warns and hides images and unsubscribe',
      (tester) async {
    final imageRequests = <bool>[];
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
    await tester.pumpWidget(ProviderScope(
      overrides: [
        accountsProvider.overrideWith((ref) async => const [account]),
        providersProvider.overrideWith((ref) async => const []),
        // The sender was allowed to always show images before.
        initialPrivacyPreferencesProvider.overrideWithValue(
            (imageSenders: {'help@naver-security.example'}, cleanLinks: true)),
        messageProvider.overrideWith((ref, request) async {
          imageRequests.add(request.remoteImages);
          return MessageDetail.fromJson({
                  'id': '9',
                  'accountId': 'a1',
                  'from': 'help@naver-security.example',
                  'subject': '계정 확인',
                  'seen': true,
                  'remoteImageCount': 2,
                  'html': '<p>확인하세요</p>',
                  'spoofWarnings': ['brand_impersonation'],
                  'unsubscribe': {
                    'url': 'https://x.example/u',
                    'oneClick': false
                  },
                });
        }),
      ],
      child: const DailyPostBoxApp(),
    ));
    await tester.pumpAndSettle();
    ProviderScope.containerOf(tester.element(find.byType(MaterialApp)))
        .read(appRouterProvider)
        .go('/accounts/a1/messages/9');
    await tester.pumpAndSettle();
    expect(find.textContaining('잘 알려진 회사 이름'), findsOneWidget);
    expect(find.text('이번만 보기'), findsNothing);
    expect(find.widgetWithText(TextButton, '수신 거부'), findsNothing);
    // Even for an allowed sender, a suspicious mail loads no remote images.
    expect(imageRequests, isNot(contains(true)));
  });
}
