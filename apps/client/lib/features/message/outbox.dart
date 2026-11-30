import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../services/offline_queue.dart';

/// "N in outbox" row while mail written offline waits to be sent.
class OutboxBanner extends ConsumerWidget {
  const OutboxBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final items = ref.watch(offlineQueueProvider).outbox;
    if (items.isEmpty) return const SizedBox.shrink();
    final strings = ref.watch(appStringsProvider);
    final scheme = Theme.of(context).colorScheme;
    return Material(
      color: scheme.tertiaryContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
        child: Row(
          children: [
            Icon(Icons.outbox_outlined,
                size: 18, color: scheme.onTertiaryContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                strings.outboxCount(items.length),
                style: Theme.of(context).textTheme.labelLarge?.copyWith(
                      color: scheme.onTertiaryContainer,
                      fontWeight: FontWeight.w700,
                    ),
              ),
            ),
            TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => const _OutboxDialog(),
              ),
              child: Text(strings.outboxTitle),
            ),
          ],
        ),
      ),
    );
  }
}

class _OutboxDialog extends ConsumerWidget {
  const _OutboxDialog();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final items = ref.watch(offlineQueueProvider).outbox;
    final queue = ref.read(offlineQueueProvider.notifier);
    return AlertDialog(
      title: Text(strings.outboxTitle),
      content: SizedBox(
        width: 480,
        child: ListView(
          shrinkWrap: true,
          children: [
            for (final item in items)
              ListTile(
                leading: Icon(
                    item.error == null ? Icons.schedule : Icons.error_outline),
                title: Text(
                    item.draft.subject.isEmpty
                        ? item.draft.to
                        : item.draft.subject,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  item.error == null
                      ? '${item.draft.to}\n${strings.outboxWaiting}'
                      : strings.outboxRefused(item.error!),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                isThreeLine: true,
                trailing: Wrap(
                  children: [
                    IconButton(
                      tooltip: strings.outboxRewrite,
                      onPressed: () async {
                        final router = GoRouter.of(context);
                        final messenger = ScaffoldMessenger.of(context);
                        final navigator = Navigator.of(context);
                        if (!await _remove(queue, item.id, messenger, strings)) {
                          return;
                        }
                        navigator.pop();
                        router.push('/compose/recover', extra: item.draft);
                      },
                      icon: const Icon(Icons.edit_outlined),
                    ),
                    IconButton(
                      tooltip: strings.outboxDelete,
                      onPressed: () async {
                        final messenger = ScaffoldMessenger.of(context);
                        await _remove(queue, item.id, messenger, strings);
                      },
                      icon: const Icon(Icons.delete_outline),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => queue.flush(ref.read(mailApiClientProvider)),
          child: Text(strings.outboxRetryNow),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(strings.close),
        ),
      ],
    );
  }
}

/// Removes a queued mail; tells the user when it cannot be held back or the
/// removal could not be saved (then it stays queued).
Future<bool> _remove(OfflineQueue queue, String id,
    ScaffoldMessengerState messenger, AppStrings strings) async {
  try {
    if (await queue.removeMail(id)) return true;
    messenger.showSnackBar(SnackBar(content: Text(strings.outboxSendingNow)));
  } on OutboxSaveError {
    messenger.showSnackBar(SnackBar(content: Text(strings.outboxRemoveFailed)));
  }
  return false;
}
