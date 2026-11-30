import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../accounts/account_providers.dart';

final storedDataProvider =
    FutureProvider.autoDispose.family<StoredData, String>((ref, accountId) =>
        ref.watch(mailApiClientProvider).fetchStoredData(accountId));

/// What the server keeps for each account, as the server counts it.
class MyDataPage extends ConsumerWidget {
  const MyDataPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final accounts = ref.watch(accountsProvider);
    return Scaffold(
      appBar: AppBar(title: Text(strings.myData)),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text(strings.myDataPrinciple),
          const SizedBox(height: 16),
          ...accounts.when(
            data: (items) => items.isEmpty
                ? [Text(strings.myDataNoAccounts)]
                : [for (final account in items) _AccountData(account)],
            loading: () => [const Center(child: CircularProgressIndicator())],
            error: (_, __) => [Text(strings.myDataLoadFailed)],
          ),
        ],
      ),
    );
  }
}

class _AccountData extends ConsumerWidget {
  const _AccountData(this.account);

  final MailAccountSummary account;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final data = ref.watch(storedDataProvider(account.id));
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(account.emailAddress,
                style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 8),
            ...data.when(
              data: (stored) => [
                for (final line in [
                  strings.storedCredential(
                      stored.credential, stored.credentialStorage),
                  strings.storedMessages(stored.storedMessages),
                  if (!stored.bodiesStored) strings.bodiesNotStored,
                  strings.storedRecipients(stored.sentRecipients),
                  strings.storedSnoozes(stored.snoozes),
                  strings.storedQueuedSends(stored.queuedSends),
                  strings.storedScheduledSends(stored.scheduledSends),
                  strings.storedReplyLater(stored.replyLaterMarks),
                  strings.storedFollowUps(stored.followUps),
                  if (stored.aiSummary) strings.aiSummaryData,
                  strings.keptUntilDeleted,
                ])
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Text('• $line'),
                  ),
              ],
              loading: () => [const LinearProgressIndicator()],
              error: (_, __) => [Text(strings.myDataLoadFailed)],
            ),
          ],
        ),
      ),
    );
  }
}
