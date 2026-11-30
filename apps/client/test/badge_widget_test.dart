import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:daily_postbox/features/accounts/accounts_page.dart';
import 'package:daily_postbox/services/badge_service.dart';
import 'package:daily_postbox/services/mail_api_client.dart';

const _account = MailAccountSummary(
  id: 'a1',
  providerId: 'naver',
  emailAddress: 'me@example.test',
  incomingProtocol: 'imap',
  authMode: 'app-password',
  syncStatus: 'idle',
  syncError: null,
  initialSync: null,
  lastSyncedAtLabel: '',
);

MailSummary _mail(String id, {bool unread = true}) => MailSummary(
      id: id,
      sender: 's$id@example.test',
      subject: 'm$id',
      snippet: '',
      receivedAtLabel: 'now',
      unread: unread,
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('widget gets the newest unread mail; showing it is off by default',
      () async {
    final container = ProviderContainer(overrides: [
      accountsProvider.overrideWith((ref) async => const [_account]),
      accountMessagesProvider.overrideWith((ref, id) async => [
            _mail('1'),
            _mail('2', unread: false),
            _mail('3'),
            _mail('4'),
            _mail('5'),
          ]),
    ]);
    addTearDown(container.dispose);
    await container.read(accountsProvider.future);
    await container.read(accountMessagesProvider('a1').future);

    expect(container.read(unreadCountProvider), 4);
    expect(container.read(recentUnreadProvider),
        ['s1@example.test: m1', 's3@example.test: m3', 's4@example.test: m4']);
    expect(container.read(widgetShowsMailProvider), isFalse);

    await container.read(widgetShowsMailProvider.notifier).set(true);
    final saved = ProviderContainer();
    addTearDown(saved.dispose);
    saved.read(widgetShowsMailProvider);
    await Future<void>.delayed(Duration.zero);
    expect(saved.read(widgetShowsMailProvider), isTrue);
  });
}
