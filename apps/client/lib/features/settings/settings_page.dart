import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../services/badge_service.dart';
import '../../services/push_service.dart';
import '../accounts/account_providers.dart';
import '../accounts/accounts_page.dart' show friendlyError;
import '../../widgets/app_shell.dart';
import '../ai/ai_settings.dart';
import 'my_data_page.dart';
import '../accounts/mail_actions.dart';
import 'mail_keys_section.dart';
import 'mail_rules_section.dart';
import '../message/templates.dart';
import '../message/privacy_settings.dart';
import 'notification_settings_section.dart';

class SettingsPage extends ConsumerWidget {
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final language = ref.watch(languageControllerProvider);
    final strings = ref.watch(appStringsProvider);

    return AppShell(
      selectedDestinationId: AppShell.settingsDestinationId,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppBar(title: Text(strings.settings)),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.all(24),
              children: [
                // The choice sits under the text, so it fits a phone even
                // at the largest text size.
                ListTile(
                  leading: const Icon(Icons.language),
                  title: Text(strings.languageSetting),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(strings.languageDescription),
                      const SizedBox(height: 8),
                      SegmentedButton<AppLanguage>(
                        segments: [
                          for (final item in AppLanguage.values)
                            ButtonSegment(
                              value: item,
                              label: Text(item.label),
                            ),
                        ],
                        selected: {language},
                        onSelectionChanged: (value) {
                          ref
                              .read(languageControllerProvider.notifier)
                              .setLanguage(value.first);
                        },
                      ),
                    ],
                  ),
                ),
                SwitchListTile(
                  value: ref.watch(cleanLinksProvider),
                  onChanged: ref.read(cleanLinksProvider.notifier).set,
                  title: Text(strings.cleanTrackingLinks),
                  subtitle: Text(strings.cleanTrackingLinksDescription),
                ),
                if (ref.watch(imageSendersProvider) case final senders
                    when senders.isNotEmpty)
                  ListTile(
                    leading: const Icon(Icons.image_outlined),
                    title: Text(strings.imageSendersSetting(senders.length)),
                    subtitle: Text(senders.join(', '),
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    trailing: TextButton(
                      onPressed: ref.read(imageSendersProvider.notifier).clear,
                      child: Text(strings.clearImageSenders),
                    ),
                  ),
                SwitchListTile(
                  value: ref.watch(markReadOnOpenProvider),
                  onChanged: ref.read(markReadOnOpenProvider.notifier).set,
                  title: Text(strings.markReadOnOpen),
                  subtitle: Text(strings.markReadOnOpenDescription),
                ),
                for (final (label, isStart) in [
                  (strings.swipeStart, true),
                  (strings.swipeEnd, false),
                ])
                  ListTile(
                    leading: Icon(isStart ? Icons.swipe_right_alt : Icons.swipe_left_alt),
                    title: Text(label),
                    // Below the label, full width: long action names at large
                    // text sizes do not fit beside it on a phone.
                    subtitle: DropdownButton<MailAction>(
                      isExpanded: true,
                      value: isStart
                          ? ref.watch(swipeActionsProvider).start
                          : ref.watch(swipeActionsProvider).end,
                      items: [
                        for (final action in MailAction.values)
                          DropdownMenuItem(
                            value: action,
                            child: Text(strings.mailActionLabel(action.name)),
                          ),
                      ],
                      onChanged: (action) {
                        if (action == null) return;
                        final swipe = ref.read(swipeActionsProvider.notifier);
                        isStart ? swipe.set(start: action) : swipe.set(end: action);
                      },
                    ),
                  ),
                SwitchListTile(
                  value: ref.watch(threadViewProvider),
                  onChanged: ref.read(threadViewProvider.notifier).set,
                  title: Text(strings.threadView),
                  subtitle: Text(strings.threadViewDescription),
                ),
                ListTile(
                  leading: const Icon(Icons.undo),
                  title: Text(strings.undoSendSetting),
                  subtitle: Text(strings.undoSendSettingDescription),
                  trailing: DropdownButton<int>(
                    value: ref.watch(undoSendDelayProvider),
                    items: [
                      for (final seconds in undoSendDelayOptions)
                        DropdownMenuItem(
                          value: seconds,
                          child: Text(strings.secondsLabel(seconds)),
                        ),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        ref.read(undoSendDelayProvider.notifier).state = value;
                      }
                    },
                  ),
                ),
                if (Platform.isAndroid || Platform.isIOS || Platform.isMacOS)
                  SwitchListTile(
                    secondary: const Icon(Icons.widgets_outlined),
                    value: ref.watch(widgetShowsMailProvider),
                    onChanged: ref.read(widgetShowsMailProvider.notifier).set,
                    title: Text(strings.widgetShowsMail),
                    subtitle: Text(strings.widgetShowsMailDescription),
                  ),
                const AiSettingsSection(),
                const MailRulesSection(),
                ExpansionTile(
                  leading: const Icon(Icons.text_snippet_outlined),
                  title: Text(strings.templates),
                  children: [
                    if (ref.watch(templatesProvider).isEmpty)
                      ListTile(title: Text(strings.noTemplates)),
                    for (final template in ref.watch(templatesProvider))
                      ListTile(
                        title: Text(template.name),
                        subtitle: Text(
                          template.subject.isEmpty ? template.body : template.subject,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: IconButton(
                          tooltip: strings.deleteTemplate(template.name),
                          onPressed: () =>
                              ref.read(templatesProvider.notifier).remove(template.name),
                          icon: const Icon(Icons.delete_outline),
                        ),
                      ),
                  ],
                ),
                ListTile(
                  leading: const Icon(Icons.shield_outlined),
                  title: Text(strings.myData),
                  subtitle: Text(strings.myDataDescription),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const MyDataPage()),
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.notifications_active_outlined),
                  title: Text(strings.registerThisDevice),
                  subtitle: Text(strings.registerThisDeviceDescription),
                  onTap: () => _registerDevice(context, ref),
                ),
                const NotificationSettingsSection(),
                const MailKeysSection(),
                const ContactKeysSection(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

Future<void> _registerDevice(BuildContext context, WidgetRef ref) async {
  final strings = ref.read(appStringsProvider);
  final messenger = ScaffoldMessenger.of(context);
  final push = ref.read(pushServiceProvider);
  void report(String message) =>
      messenger.showSnackBar(SnackBar(content: Text(message)));

  if (!push.isSupported) {
    report(strings.pushUnsupported);
    return;
  }
  try {
    final token = await push.getDeviceToken();
    if (token == null) return;
    await ref.read(mailApiClientProvider).registerPushToken(
          platform: push.platformName,
          token: token,
        );
    await push.markRegistered();
    report(strings.pushRegistered);
  } on PlatformException catch (error) {
    report(error.code == 'permission-denied'
        ? strings.pushPermissionDenied
        : strings.pushRegistrationFailed(error.message ?? error.code));
  } catch (error) {
    report(strings.pushRegistrationFailed(friendlyError(error, strings)));
  }
}
