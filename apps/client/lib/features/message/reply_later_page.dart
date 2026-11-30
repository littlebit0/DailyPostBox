import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../core/i18n/language_controller.dart';
import '../accounts/folder_page.dart' show messageLocation;
import '../../services/mail_api_client.dart';
import '../../widgets/app_shell.dart';

final replyLaterProvider =
    FutureProvider.autoDispose<List<ReplyLaterItem>>((ref) {
  return ref.watch(mailApiClientProvider).fetchReplyLater();
});

final followUpsProvider = FutureProvider.autoDispose<List<FollowUpItem>>((ref) {
  return ref.watch(mailApiClientProvider).fetchFollowUps();
});

/// Choices for "remind me if nobody answers"; null is off.
const followUpDayOptions = <int?>[null, 1, 3, 7];

/// Mail marked "reply later", and sent mail waiting for an answer.
class ReplyLaterPage extends ConsumerWidget {
  const ReplyLaterPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final marked = ref.watch(replyLaterProvider);
    final waiting = ref.watch(followUpsProvider);
    final language = strings.currentLanguage.locale.languageCode;
    return AppShell(
      selectedDestinationId: AppShell.replyLaterDestinationId,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppBar(
            title: Text(strings.replyLater),
            actions: [
              IconButton(
                tooltip: strings.refresh,
                onPressed: () {
                  ref.invalidate(replyLaterProvider);
                  ref.invalidate(followUpsProvider);
                },
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          Expanded(
            child: ListView(
              children: [
                _Section(strings.replyLater),
                ...marked.when(
                  data: (items) => items.isEmpty
                      ? [ListTile(title: Text(strings.noReplyLater))]
                      : [
                          for (final item in items)
                            ListTile(
                              leading: const Icon(Icons.bookmark_outline),
                              title: Text(item.message.subject,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                              subtitle: Text(item.message.sender,
                                  maxLines: 1, overflow: TextOverflow.ellipsis),
                              trailing: Text(item.message.receivedAtLabel),
                              onTap: () => context.go(
                                messageLocation(item.accountId, item.message.id, item.mailbox),
                                extra: const {'disableTransition': true},
                              ),
                            ),
                        ],
                  loading: () => const [LinearProgressIndicator()],
                  error: (error, stackTrace) =>
                      [ListTile(title: Text(strings.replyLaterLoadFailed))],
                ),
                _Section(strings.waitingForReply),
                ...waiting.when(
                  data: (items) => items.isEmpty
                      ? [ListTile(title: Text(strings.noFollowUps))]
                      : [
                          for (final item in items)
                            ListTile(
                              leading: const Icon(Icons.alarm),
                              title: Text(
                                  item.subject.isEmpty
                                      ? strings.noSubject
                                      : item.subject,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis),
                              subtitle: Text(
                                '${item.to.join(', ')}\n${strings.remindsAt(DateFormat.yMMMd(language).add_Hm().format(item.dueAt))}',
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              isThreeLine: true,
                              trailing: IconButton(
                                tooltip: strings.cancelFollowUp,
                                onPressed: () async {
                                  final container = ProviderScope.containerOf(
                                      context,
                                      listen: false);
                                  final messenger =
                                      ScaffoldMessenger.maybeOf(context);
                                  try {
                                    await container
                                        .read(mailApiClientProvider)
                                        .cancelFollowUp(item.id);
                                  } catch (_) {
                                    messenger?.showSnackBar(SnackBar(
                                        content: Text(
                                            strings.cancelFollowUpFailed)));
                                  }
                                  container.invalidate(followUpsProvider);
                                },
                                icon: const Icon(Icons.alarm_off),
                              ),
                            ),
                        ],
                  loading: () => const [LinearProgressIndicator()],
                  error: (error, stackTrace) =>
                      [ListTile(title: Text(strings.replyLaterLoadFailed))],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section(this.title);

  final String title;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(title, style: Theme.of(context).textTheme.titleSmall),
      );
}
