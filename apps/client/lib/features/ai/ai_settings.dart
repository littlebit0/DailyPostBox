import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../accounts/account_providers.dart';

const _aiConsentKey = 'ai_features_on';

/// Whether the user turned AI summary and reply drafts on (off by default).
Future<bool> loadAiConsent() async {
  try {
    return (await SharedPreferences.getInstance()).getBool(_aiConsentKey) ??
        false;
  } catch (_) {
    return false;
  }
}

/// main() overrides this with the saved choice.
final initialAiConsentProvider = Provider<bool>((ref) => false);

class AiConsentController extends Notifier<bool> {
  @override
  bool build() => ref.read(initialAiConsentProvider);

  Future<void> set(bool value) async {
    state = value;
    try {
      await (await SharedPreferences.getInstance()).setBool(_aiConsentKey, value);
    } catch (_) {
      // Still applies for this run if it cannot be saved.
    }
  }
}

final aiConsentProvider =
    NotifierProvider<AiConsentController, bool>(AiConsentController.new);

// autoDispose: a failed /features check is retried the next time it is needed.
final aiServerEnabledProvider = FutureProvider.autoDispose<bool>((ref) async {
  try {
    return await ref.watch(mailApiClientProvider).fetchAiSummaryEnabled();
  } catch (_) {
    return false;
  }
});

/// AI features for one account: the server offers them, the user agreed,
/// and they are not turned off for that account.
final aiAvailableProvider =
    Provider.autoDispose.family<bool, String>((ref, accountId) {
  if (!ref.watch(aiConsentProvider)) return false;
  if (ref.watch(aiServerEnabledProvider).valueOrNull != true) return false;
  final account = ref
      .watch(accountsProvider)
      .valueOrNull
      ?.where((item) => item.id == accountId)
      .firstOrNull;
  return account != null && !account.aiDisabled;
});

/// Settings: the switch with what turning it on sends where, and the
/// per-account switches.
class AiSettingsSection extends ConsumerWidget {
  const AiSettingsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final consent = ref.watch(aiConsentProvider);
    final serverEnabled = ref.watch(aiServerEnabledProvider).valueOrNull == true;
    final accounts = ref.watch(accountsProvider).valueOrNull ?? const [];
    return Column(
      children: [
        SwitchListTile(
          secondary: const Icon(Icons.auto_awesome_outlined),
          value: consent,
          title: Text(strings.aiFeatures),
          subtitle: Text(
              serverEnabled ? strings.aiFeaturesDescription : strings.aiServerOff),
          onChanged: !serverEnabled && !consent
              ? null
              : (value) async {
                  if (value && !await _confirm(context, strings)) return;
                  await ref.read(aiConsentProvider.notifier).set(value);
                },
        ),
        if (consent)
          for (final account in accounts)
            SwitchListTile(
              contentPadding: const EdgeInsetsDirectional.only(start: 72, end: 16),
              value: !account.aiDisabled,
              title: Text(account.emailAddress),
              onChanged: (value) async {
                final messenger = ScaffoldMessenger.of(context);
                try {
                  await ref
                      .read(mailApiClientProvider)
                      .setAccountAi(account.id, value);
                  ref.invalidate(accountsProvider);
                } catch (_) {
                  messenger.showSnackBar(
                      SnackBar(content: Text(strings.aiAccountToggleFailed)));
                }
              },
            ),
      ],
    );
  }

  Future<bool> _confirm(BuildContext context, AppStrings strings) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(strings.aiConsentTitle),
          content: Text(strings.aiConsentBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(strings.aiConsentAccept),
            ),
          ],
        ),
      ) ??
      false;
}
