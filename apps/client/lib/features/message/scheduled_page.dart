import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../widgets/app_shell.dart';

final scheduledMailProvider =
    FutureProvider.autoDispose<List<ScheduledMail>>((ref) {
  return ref.watch(mailApiClientProvider).fetchScheduledMail();
});

/// Asks for a date, then a time; null if either is dismissed. Defaults to
/// tomorrow 09:00, and never offers a time in the past.
Future<DateTime?> pickSendTime(BuildContext context,
    {DateTime? initial}) async {
  final now = DateTime.now();
  final start = initial ?? DateTime(now.year, now.month, now.day + 1, 9);
  final date = await showDatePicker(
    context: context,
    initialDate: start.isBefore(now) ? now : start,
    firstDate: DateTime(now.year, now.month, now.day),
    lastDate: now.add(const Duration(days: 365)),
  );
  if (date == null || !context.mounted) return null;
  final time = await showTimePicker(
    context: context,
    initialTime: TimeOfDay.fromDateTime(start),
  );
  if (time == null) return null;
  return DateTime(date.year, date.month, date.day, time.hour, time.minute);
}

String formatSendTime(DateTime time, AppStrings strings) =>
    DateFormat.yMMMd(strings.currentLanguage.locale.languageCode)
        .add_Hm()
        .format(time);

class ScheduledPage extends ConsumerWidget {
  const ScheduledPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final items = ref.watch(scheduledMailProvider);
    return AppShell(
      selectedDestinationId: AppShell.scheduledDestinationId,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppBar(
            title: Text(strings.scheduledMail),
            actions: [
              IconButton(
                tooltip: strings.refresh,
                onPressed: () => ref.invalidate(scheduledMailProvider),
                icon: const Icon(Icons.refresh),
              ),
            ],
          ),
          Expanded(
            child: items.when(
              data: (list) => list.isEmpty
                  ? Center(child: Text(strings.noScheduledMail))
                  : ListView.separated(
                      itemCount: list.length,
                      separatorBuilder: (context, index) =>
                          const Divider(height: 1),
                      itemBuilder: (context, index) =>
                          _ScheduledRow(item: list[index]),
                    ),
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, stackTrace) =>
                  Center(child: Text(strings.scheduledLoadFailed)),
            ),
          ),
        ],
      ),
    );
  }
}

class _ScheduledRow extends ConsumerWidget {
  const _ScheduledRow({required this.item});

  final ScheduledMail item;

  Future<void> _run(BuildContext context, WidgetRef ref,
      Future<void> Function(MailApiClient) action) async {
    final messenger = ScaffoldMessenger.of(context);
    final strings = ref.read(appStringsProvider);
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await action(container.read(mailApiClientProvider));
    } catch (_) {
      messenger
          .showSnackBar(SnackBar(content: Text(strings.scheduledChangeFailed)));
    }
    container.invalidate(scheduledMailProvider);
  }

  Future<void> _edit(BuildContext context, WidgetRef ref) async {
    final strings = ref.read(appStringsProvider);
    final subject = TextEditingController(text: item.subject);
    final body = TextEditingController(text: item.body);
    final save = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(strings.editScheduled),
        content: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: subject,
                decoration: InputDecoration(labelText: strings.subject),
              ),
              TextField(
                controller: body,
                minLines: 6,
                maxLines: 12,
                decoration: InputDecoration(labelText: strings.body),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(strings.save),
          ),
        ],
      ),
    );
    if (save == true && context.mounted) {
      await _run(
          context,
          ref,
          (client) => client.updateScheduledMail(
                item.id,
                subject: subject.text,
                body: body.text,
              ));
    }
    subject.dispose();
    body.dispose();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final failed = item.status == 'failed';
    return ListTile(
      leading: Icon(
        failed ? Icons.error_outline : Icons.schedule_send,
        color: failed ? Theme.of(context).colorScheme.error : null,
      ),
      title: Text(
        item.subject.isEmpty ? strings.noSubject : item.subject,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        failed
            ? strings.scheduledFailed(item.error ?? '')
            : '${item.to.join(', ')}\n${strings.sendsAt(formatSendTime(item.sendAt, strings))}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      isThreeLine: true,
      trailing: item.status == 'sending'
          ? const SizedBox.square(
              dimension: 20, child: CircularProgressIndicator(strokeWidth: 2))
          : Wrap(
              children: [
                IconButton(
                  tooltip: strings.changeSendTime,
                  onPressed: () async {
                    final time =
                        await pickSendTime(context, initial: item.sendAt);
                    if (time == null || !context.mounted) return;
                    await _run(
                        context,
                        ref,
                        (client) =>
                            client.updateScheduledMail(item.id, sendAt: time));
                  },
                  icon: const Icon(Icons.edit_calendar_outlined),
                ),
                IconButton(
                  tooltip: strings.editScheduled,
                  onPressed: () => _edit(context, ref),
                  icon: const Icon(Icons.edit_outlined),
                ),
                IconButton(
                  tooltip: strings.cancelScheduled,
                  onPressed: () => _run(context, ref,
                      (client) => client.cancelScheduledMail(item.id)),
                  icon: const Icon(Icons.cancel_schedule_send_outlined),
                ),
              ],
            ),
    );
  }
}
