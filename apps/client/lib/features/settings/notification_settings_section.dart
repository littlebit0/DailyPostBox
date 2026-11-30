import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';

final notificationSettingsProvider =
    FutureProvider<NotificationSettings>((ref) {
  return ref.watch(mailApiClientProvider).fetchNotificationSettings();
});

/// The address inside `Name <a@b.c>`, lowercased; the whole value otherwise.
String vipAddress(String sender) {
  final match = RegExp(r'<([^<>\s]+@[^<>\s]+)>').firstMatch(sender);
  return (match?.group(1) ?? sender.split(',').first).trim().toLowerCase();
}

/// Saves [next] on the server and shows the stored result; a failure keeps
/// the previous settings and says so.
Future<void> saveNotificationSettings(
  WidgetRef ref,
  BuildContext context,
  Future<NotificationSettings> Function(MailApiClient client) save,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final strings = ref.read(appStringsProvider);
  // The page may close before the request ends; the container outlives it.
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    await save(container.read(mailApiClientProvider));
  } catch (_) {
    messenger.showSnackBar(
      SnackBar(content: Text(strings.notificationSettingsFailed)),
    );
  }
  container.invalidate(notificationSettingsProvider);
}

class NotificationSettingsSection extends ConsumerWidget {
  const NotificationSettingsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final settings = ref.watch(notificationSettingsProvider);
    return settings.when(
      loading: () => const SizedBox.shrink(),
      // Older or unreachable servers: hide the section rather than fail settings.
      error: (error, stackTrace) => const SizedBox.shrink(),
      data: (value) {
        void save(NotificationSettings next) => saveNotificationSettings(
              ref,
              context,
              (client) => client.saveNotificationSettings(next),
            );

        Future<String?> pickTime(String current) async {
          final parts = current.split(':').map(int.parse).toList();
          final picked = await showTimePicker(
            context: context,
            initialTime: TimeOfDay(hour: parts[0], minute: parts[1]),
          );
          if (picked == null) return null;
          String two(int n) => n.toString().padLeft(2, '0');
          return '${two(picked.hour)}:${two(picked.minute)}';
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Divider(height: 32),
            Text(strings.notificationRules,
                style: Theme.of(context).textTheme.titleSmall),
            SwitchListTile(
              value: value.showPreview,
              onChanged: (show) => save(value.copyWith(showPreview: show)),
              title: Text(strings.notificationPreview),
              subtitle: Text(strings.notificationPreviewDescription),
            ),
            SwitchListTile(
              value: value.hasQuietHours,
              onChanged: (on) => save(on
                  ? value.copyWith(quietStart: '23:00', quietEnd: '07:00')
                  : value.copyWith(clearQuiet: true)),
              title: Text(strings.quietHours),
              subtitle: Text(strings.quietHoursDescription),
            ),
            if (value.hasQuietHours) ...[
              ListTile(
                title: Text(strings.quietHoursRange),
                trailing: Wrap(
                  spacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: () async {
                        final time = await pickTime(value.quietStart!);
                        if (time != null) {
                          save(value.copyWith(quietStart: time));
                        }
                      },
                      child: Text(value.quietStart!),
                    ),
                    OutlinedButton(
                      onPressed: () async {
                        final time = await pickTime(value.quietEnd!);
                        if (time != null) save(value.copyWith(quietEnd: time));
                      },
                      child: Text(value.quietEnd!),
                    ),
                  ],
                ),
              ),
              SwitchListTile(
                value: value.quietWeekends,
                onChanged: (on) => save(value.copyWith(quietWeekends: on)),
                title: Text(strings.quietWeekends),
              ),
            ],
            ListTile(
              title: Text(strings.vipSenders),
              subtitle: value.vips.isEmpty
                  ? Text(strings.vipSendersEmpty)
                  : Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        for (final address in value.vips)
                          InputChip(
                            label: Text(address),
                            deleteButtonTooltipMessage:
                                strings.removeVip(address),
                            onDeleted: () => saveNotificationSettings(
                              ref,
                              context,
                              (client) => client.setVip(address, false),
                            ),
                          ),
                      ],
                    ),
            ),
          ],
        );
      },
    );
  }
}
