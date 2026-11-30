import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';

// autoDispose: a failed load (server offline) is retried when settings reopen.
final mailRulesProvider = FutureProvider.autoDispose<MailRules>((ref) {
  return ref.watch(mailApiClientProvider).fetchMailRules();
});

class _SavingController extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool value) => state = value;
}

// True while a save runs; rule-list buttons wait so one edit cannot undo another.
final _rulesSavingProvider =
    NotifierProvider<_SavingController, bool>(_SavingController.new);

/// The address inside `Name <a@b.c>`, lowercased; the whole value otherwise.
String senderAddressOf(String sender) {
  final match = RegExp(r'<([^<>\s]+@[^<>\s]+)>').firstMatch(sender);
  return (match?.group(1) ?? sender.split(',').first).trim().toLowerCase();
}

Future<void> _save(
  BuildContext context,
  WidgetRef ref,
  Future<void> Function(MailApiClient client) action,
) async {
  final messenger = ScaffoldMessenger.of(context);
  final strings = ref.read(appStringsProvider);
  // The page may close before the request ends; the container outlives it.
  final container = ProviderScope.containerOf(context, listen: false);
  container.read(_rulesSavingProvider.notifier).set(true);
  try {
    await action(container.read(mailApiClientProvider));
  } catch (_) {
    messenger.showSnackBar(SnackBar(content: Text(strings.rulesSaveFailed)));
  }
  container.read(_rulesSavingProvider.notifier).set(false);
  container.invalidate(mailRulesProvider);
}

class MailRulesSection extends ConsumerWidget {
  const MailRulesSection({super.key});

  List<String> _actions(MailRule rule, AppStrings strings) => [
        if (rule.category != null) strings.senderDecisionLabel(rule.category!),
        if (rule.markRead) strings.ruleMarkRead,
        if (rule.moveTo != null)
          '${strings.ruleMove} ${rule.moveTo == 'archive' ? strings.archiveMessage : rule.moveTo == 'trash' ? strings.trashMessage : rule.moveTo}',
      ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final rules = ref.watch(mailRulesProvider);
    // Also while the list reloads after a save: until then it is stale.
    final busy = ref.watch(_rulesSavingProvider) || rules.isLoading;
    return rules.when(
      loading: () => const SizedBox.shrink(),
      // Older or unreachable servers: hide the section.
      error: (error, stackTrace) => const SizedBox.shrink(),
      data: (value) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Divider(height: 32),
          Text(strings.mailRules,
              style: Theme.of(context).textTheme.titleSmall),
          SwitchListTile(
            value: value.screening,
            onChanged: (on) => _save(
                context, ref, (client) => client.saveMailRules(screening: on)),
            title: Text(strings.screeningSetting),
            subtitle: Text(strings.screeningDescription),
          ),
          SwitchListTile(
            value: value.muteNewsletters,
            onChanged: (on) => _save(context, ref,
                (client) => client.saveMailRules(muteNewsletters: on)),
            title: Text(strings.muteNewsletters),
          ),
          for (final rule in value.rules)
            ListTile(
              leading: const Icon(Icons.rule),
              title: Text(strings.ruleSummary(
                  rule.field, rule.contains, _actions(rule, strings))),
              trailing: IconButton(
                tooltip: strings.deleteRule,
                onPressed: busy
                    ? null
                    : () => _save(
                          context,
                          ref,
                          (client) => client.saveMailRules(rules: [
                            for (final item in value.rules)
                              if (item.id != rule.id) item,
                          ]),
                        ),
                icon: const Icon(Icons.delete_outline),
              ),
            ),
          if (value.unsubscribed.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(strings.unsubscribedSenders, style: Theme.of(context).textTheme.labelLarge),
            for (final entry in value.unsubscribed.entries)
              SwitchListTile(
                value: entry.value,
                onChanged: (on) => _save(context, ref, (client) => client.markUnsubscribed(entry.key, on)),
                title: Text(entry.key),
                subtitle: Text(strings.autoArchiveLater),
                secondary: IconButton(
                  tooltip: strings.forgetUnsubscribed,
                  onPressed: () => _save(context, ref, (client) => client.markUnsubscribed(entry.key, null)),
                  icon: const Icon(Icons.close),
                ),
              ),
          ],
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: busy
                  ? null
                  : () async {
                      final rule = await showDialog<MailRule>(
                        context: context,
                        builder: (context) => const _RuleDialog(),
                      );
                      if (rule == null || !context.mounted) return;
                      await _save(
                          context,
                          ref,
                          (client) => client
                              .saveMailRules(rules: [...value.rules, rule]));
                    },
              icon: const Icon(Icons.add),
              label: Text(strings.addRule),
            ),
          ),
          // Undoes a block or category, e.g. a sender blocked by mistake.
          if (value.senders.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 16),
              child: Text(strings.senderDecisions,
                  style: Theme.of(context).textTheme.titleSmall),
            ),
          for (final MapEntry(key: address, value: decision)
              in value.senders.entries)
            ListTile(
              leading: const Icon(Icons.person_outline),
              title: Text(address),
              subtitle: Text(strings.senderDecisionLabel(decision)),
              trailing: IconButton(
                tooltip: strings.forgetSenderDecision,
                onPressed: busy
                    ? null
                    : () => _save(context, ref,
                        (client) => client.decideSender(address, null)),
                icon: const Icon(Icons.delete_outline),
              ),
            ),
        ],
      ),
    );
  }
}

class _RuleDialog extends ConsumerStatefulWidget {
  const _RuleDialog();

  @override
  ConsumerState<_RuleDialog> createState() => _RuleDialogState();
}

class _RuleDialogState extends ConsumerState<_RuleDialog> {
  final _contains = TextEditingController();
  String _field = 'from';
  String? _category;
  bool _markRead = false;
  String? _moveTo;

  @override
  void dispose() {
    _contains.dispose();
    super.dispose();
  }

  bool get _valid =>
      _contains.text.trim().isNotEmpty &&
      (_category != null || _markRead || _moveTo != null);

  @override
  Widget build(BuildContext context) {
    final strings = ref.watch(appStringsProvider);
    return AlertDialog(
      title: Text(strings.addRule),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButton<String>(
              value: _field,
              isExpanded: true,
              items: [
                DropdownMenuItem(
                    value: 'from', child: Text(strings.ruleFieldFrom)),
                DropdownMenuItem(
                    value: 'subject', child: Text(strings.ruleFieldSubject)),
              ],
              onChanged: (value) => setState(() => _field = value ?? 'from'),
            ),
            TextField(
              controller: _contains,
              decoration: InputDecoration(labelText: strings.ruleContains),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            DropdownButton<String?>(
              value: _category,
              isExpanded: true,
              hint: Text(strings.ruleCategory),
              items: [
                DropdownMenuItem(
                    value: null,
                    child:
                        Text('${strings.ruleCategory}: ${strings.ruleNone}')),
                for (final category in const [
                  'person',
                  'notification',
                  'newsletter'
                ])
                  DropdownMenuItem(
                      value: category,
                      child: Text(strings.senderDecisionLabel(category))),
              ],
              onChanged: (value) => setState(() => _category = value),
            ),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              value: _markRead,
              onChanged: (value) => setState(() => _markRead = value ?? false),
              title: Text(strings.ruleMarkRead),
            ),
            DropdownButton<String?>(
              value: _moveTo,
              isExpanded: true,
              items: [
                DropdownMenuItem(
                    value: null,
                    child: Text('${strings.ruleMove}: ${strings.ruleNone}')),
                DropdownMenuItem(
                    value: 'archive',
                    child:
                        Text('${strings.ruleMove}: ${strings.archiveMessage}')),
                DropdownMenuItem(
                    value: 'trash',
                    child:
                        Text('${strings.ruleMove}: ${strings.trashMessage}')),
              ],
              onChanged: (value) => setState(() => _moveTo = value),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(strings.cancel)),
        FilledButton(
          onPressed: _valid
              ? () => Navigator.of(context).pop(MailRule(
                    field: _field,
                    contains: _contains.text.trim(),
                    category: _category,
                    markRead: _markRead,
                    moveTo: _moveTo,
                  ))
              : null,
          child: Text(strings.save),
        ),
      ],
    );
  }
}

/// Allow, block or classify a message's sender (message screen menu).
class SenderDecisionMenu extends ConsumerWidget {
  const SenderDecisionMenu(
      {super.key, required this.sender, required this.onDecided});

  final String sender;

  /// Gets the container: the page may close before the request ends.
  final void Function(ProviderContainer container) onDecided;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    return PopupMenuButton<String>(
      tooltip: strings.senderDecision,
      icon: const Icon(Icons.person_search_outlined),
      onSelected: (decision) async {
        final container = ProviderScope.containerOf(context, listen: false);
        await _save(context, ref,
            (client) => client.decideSender(senderAddressOf(sender), decision));
        onDecided(container);
      },
      itemBuilder: (context) => [
        for (final decision in const [
          'allow',
          'block',
          'person',
          'notification',
          'newsletter'
        ])
          PopupMenuItem(
              value: decision,
              child: Text(strings.senderDecisionLabel(decision))),
      ],
    );
  }
}
