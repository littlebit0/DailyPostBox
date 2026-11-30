import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_crypto/contact_keys.dart';
import '../../services/mail_crypto/mail_crypto_error.dart';
import '../../services/mail_crypto/mail_keys.dart';

/// Lists, imports and deletes the private keys used to read encrypted mail.
class MailKeysSection extends ConsumerWidget {
  const MailKeysSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final keys = ref.watch(mailKeysProvider);
    return ExpansionTile(
      leading: const Icon(Icons.key_outlined),
      title: Text(strings.mailKeys),
      subtitle: Text(strings.mailKeysDescription),
      children: [
        ...keys.when(
          data: (items) => [
            if (items.isEmpty) ListTile(title: Text(strings.noMailKeys)),
            for (final key in items)
              ListTile(
                leading: Icon(key.kind == MailKeyKind.smime
                    ? Icons.badge_outlined
                    : Icons.vpn_key_outlined),
                title: Text(key.label),
                subtitle: Text(key.kind == MailKeyKind.smime ? 'S/MIME' : 'OpenPGP'),
                trailing: IconButton(
                  tooltip: strings.deleteMailKey(key.label),
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => _delete(context, ref, key),
                ),
              ),
          ],
          loading: () => [const LinearProgressIndicator()],
          error: (_, __) => [ListTile(title: Text(strings.mailKeySaveFailed))],
        ),
        ListTile(
          leading: const Icon(Icons.file_open_outlined),
          title: Text(strings.importSmimeKey),
          onTap: () => _importSmime(context, ref),
        ),
        ListTile(
          leading: const Icon(Icons.file_open_outlined),
          title: Text(strings.importOpenPgpKey),
          onTap: () => _importOpenPgp(context, ref),
        ),
      ],
    );
  }
}

// Validation (key derivation, RSA checks) runs off the UI isolate; top level,
// so each closure sent there holds only its arguments.
Future<MailKey> _checkPkcs12(Uint8List bytes, String password) =>
    Isolate.run(() => smimeKeyFromPkcs12(bytes, password));
Future<MailKey> _checkOpenPgp(String armored, String passphrase) =>
    Isolate.run(() => openPgpKeyFromArmored(armored, passphrase));
Future<List<ContactKey>> _readContactKeys(Uint8List bytes) =>
    Isolate.run(() => contactKeysFromFile(bytes));

Future<void> _importSmime(BuildContext context, WidgetRef ref) async {
  final strings = ref.read(appStringsProvider);
  // No type filter: iOS needs UTIs for one, and the parser checks the file anyway.
  final file = await openFile();
  if (file == null || !context.mounted) return;
  final bytes = await file.readAsBytes();
  if (!context.mounted) return;
  final password = TextEditingController();
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(strings.importSmimeKey),
      content: TextField(
        controller: password,
        obscureText: true,
        autofocus: true,
        decoration: InputDecoration(labelText: strings.smimePassword),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(strings.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(strings.importKey)),
      ],
    ),
  );
  final secret = password.text;
  password.dispose();
  if (confirmed != true || !context.mounted) return;
  await _save(context, ref, () => _checkPkcs12(bytes, secret));
}

Future<void> _importOpenPgp(BuildContext context, WidgetRef ref) async {
  final strings = ref.read(appStringsProvider);
  final armored = TextEditingController();
  final passphrase = TextEditingController();
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(strings.importOpenPgpKey),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: armored,
                minLines: 4,
                maxLines: 8,
                decoration: InputDecoration(hintText: strings.armoredKeyHint),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  icon: const Icon(Icons.file_open_outlined),
                  label: Text(strings.chooseKeyFile),
                  onPressed: () async {
                    final file = await openFile();
                    if (file == null) return;
                    // Armored keys are ASCII; latin1 never throws on stray bytes.
                    armored.text = latin1.decode(await file.readAsBytes());
                  },
                ),
              ),
              TextField(
                controller: passphrase,
                obscureText: true,
                decoration: InputDecoration(labelText: strings.openPgpPassphrase),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(strings.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(strings.importKey)),
      ],
    ),
  );
  final key = armored.text;
  final secret = passphrase.text;
  armored.dispose();
  passphrase.dispose();
  if (confirmed != true || !context.mounted) return;
  await _save(context, ref, () => _checkOpenPgp(key, secret));
}

Future<void> _save(BuildContext context, WidgetRef ref, Future<MailKey> Function() check) async {
  final strings = ref.read(appStringsProvider);
  final messenger = ScaffoldMessenger.of(context);
  void report(String message) => messenger.showSnackBar(SnackBar(content: Text(message)));
  final MailKey key;
  try {
    key = await check();
  } on MailCryptoException catch (error) {
    report(strings.mailCryptoError(error.error));
    return;
  } catch (_) {
    report(strings.mailCryptoError(MailCryptoError.damaged));
    return;
  }
  try {
    await ref.read(mailKeysProvider.notifier).add(key);
    report(strings.mailKeyImported(key.label));
  } catch (_) {
    report(strings.mailKeySaveFailed);
  }
}

Future<void> _delete(BuildContext context, WidgetRef ref, MailKey key) async {
  final strings = ref.read(appStringsProvider);
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(strings.deleteMailKey(key.label)),
      content: Text(strings.deleteMailKeyConfirm),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: Text(strings.cancel)),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(strings.delete)),
      ],
    ),
  );
  if (confirmed != true) return;
  try {
    await ref.read(mailKeysProvider.notifier).remove(key.id);
  } catch (_) {
    if (context.mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(strings.mailKeySaveFailed)));
    }
  }
}

/// Lists, imports and deletes other people's public keys and certificates,
/// used to encrypt mail to them.
class ContactKeysSection extends ConsumerWidget {
  const ContactKeysSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final keys = ref.watch(contactKeysProvider);
    return ExpansionTile(
      leading: const Icon(Icons.contact_mail_outlined),
      title: Text(strings.contactKeys),
      subtitle: Text(strings.contactKeysDescription),
      children: [
        ...keys.when(
          data: (items) => [
            if (items.isEmpty) ListTile(title: Text(strings.noContactKeys)),
            for (final key in items)
              ListTile(
                leading: Icon(key.kind == MailKeyKind.smime
                    ? Icons.badge_outlined
                    : Icons.vpn_key_outlined),
                title: Text(key.label),
                subtitle: Text(
                    '${key.kind == MailKeyKind.smime ? 'S/MIME' : 'OpenPGP'} · ${key.emails.join(', ')}'),
                trailing: IconButton(
                  tooltip: strings.deleteContactKey(key.label),
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () async {
                    try {
                      await ref.read(contactKeysProvider.notifier).remove(key.id);
                    } catch (_) {
                      if (context.mounted) {
                        ScaffoldMessenger.of(context)
                            .showSnackBar(SnackBar(content: Text(strings.mailKeySaveFailed)));
                      }
                    }
                  },
                ),
              ),
          ],
          loading: () => [const LinearProgressIndicator()],
          error: (_, __) => [ListTile(title: Text(strings.mailKeySaveFailed))],
        ),
        ListTile(
          leading: const Icon(Icons.file_open_outlined),
          title: Text(strings.importContactKey),
          onTap: () async {
            final file = await openFile();
            if (file == null || !context.mounted) return;
            final bytes = await file.readAsBytes();
            if (!context.mounted) return;
            await saveContactKeys(context, ref, () => _readContactKeys(bytes));
          },
        ),
      ],
    );
  }
}

/// Reads keys with [read] and stores them, reporting the result.
Future<void> saveContactKeys(
  BuildContext context,
  WidgetRef ref,
  Future<List<ContactKey>> Function() read,
) async {
  final strings = ref.read(appStringsProvider);
  final messenger = ScaffoldMessenger.of(context);
  void report(String message) => messenger.showSnackBar(SnackBar(content: Text(message)));
  final List<ContactKey> keys;
  try {
    keys = await read();
  } on MailCryptoException catch (error) {
    report(strings.mailCryptoError(error.error));
    return;
  } catch (_) {
    report(strings.mailCryptoError(MailCryptoError.damaged));
    return;
  }
  if (keys.isEmpty) {
    report(strings.noSenderKey);
    return;
  }
  try {
    await ref.read(contactKeysProvider.notifier).add(keys);
    report(strings.contactKeysSaved([for (final key in keys) key.label]));
  } catch (_) {
    report(strings.mailKeySaveFailed);
  }
}
