import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:daily_postbox/services/push_service.dart';

void main() {
  test('push payloads open the right message; incomplete ones are ignored', () {
    expect(
      openRequestFrom({'accountId': 'a1', 'providerMessageId': '42', 'aps': {}}),
      (accountId: 'a1', messageId: '42'),
    );
    expect(openRequestFrom({'accountId': 'a1'}), isNull);
    expect(openRequestFrom({'accountId': 'a1', 'providerMessageId': 42}), isNull);
    expect(openRequestFrom({'accountId': '', 'providerMessageId': '1'}), isNull);
  });

  test('foreground summaries without a message id are still shown', () {
    expect(foregroundAlertTarget({'accountId': 'a1'}), (accountId: 'a1', messageId: ''));
    expect(
      foregroundAlertTarget({'accountId': 'a1', 'providerMessageId': '42'}),
      (accountId: 'a1', messageId: '42'),
    );
    expect(foregroundAlertTarget({'providerMessageId': '42'}), isNull);
    // Tapping a summary opens no message.
    expect(openRequestFrom({'accountId': 'a1', 'providerMessageId': ''}), isNull);
  });

  test('SSE stream yields new-mail events and skips pings and bad data', () async {
    final controller = StreamController<List<int>>();
    final events = parseMailEvents(controller.stream).toList();
    // Split mid-line on purpose: chunks do not follow event boundaries.
    controller
      ..add(utf8.encode(': connected\n\nevent: new-mail\ndata: {"accountId":"a1",'))
      ..add(utf8.encode('"providerMessageId":"42","from":"boss@example.com","subject":"플랜"}\n\n'))
      ..add(utf8.encode(': ping\n\nevent: new-mail\ndata: not json\n\n'))
      ..add(utf8.encode('event: other\ndata: {}\n\n'));
    await controller.close();
    final result = await events;
    expect(result.length, 1);
    expect(result.single.accountId, 'a1');
    expect(result.single.messageId, '42');
    expect(result.single.subject, '플랜');
  });

  test('Android channel ids match the server rule', () {
    expect(androidChannelId('acc-1'), 'mail_acc-1');
    expect(androidChannelId('a.b@c'), 'mail_a_b_c');
    expect(androidChannelId('x' * 80).length, 'mail_'.length + 60);
  });

  test('taps before the router listens are kept; a repeated tap opens once', () async {
    final push = PushService();
    push.debugOpen((accountId: 'a1', messageId: '1'));
    push.debugOpen((accountId: 'a1', messageId: '1'));
    push.debugOpen((accountId: 'a1', messageId: '2'));
    final opened = <OpenMessageRequest>[];
    final subscription = push.openRequests.listen(opened.add);
    await Future<void>.delayed(Duration.zero);
    expect(opened, [
      (accountId: 'a1', messageId: '1'),
      (accountId: 'a1', messageId: '2'),
    ]);
    await subscription.cancel();
  });
}
