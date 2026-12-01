import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../services/mail_crypto/contact_keys.dart';
import '../../services/mail_crypto/mail_crypto_error.dart';
import '../../services/mail_crypto/mail_decryptor.dart';
import '../../services/mail_crypto/mail_keys.dart';

typedef EncryptedMessageRequest = ({String accountId, String messageId, String? mailbox});

/// The decrypted text of an encrypted message and the signature inside it.
/// Kept in memory only while the message is open (autoDispose); never
/// written to the mail cache or sent anywhere.
final decryptedMailProvider =
    FutureProvider.autoDispose.family<DecryptedMail, EncryptedMessageRequest>((ref, request) async {
  final keys = await ref.read(mailKeysProvider.future);
  if (keys.isEmpty) throw const MailCryptoException(MailCryptoError.noKeys);
  // Unreadable saved contacts only cost the "saved key" match, not the message.
  final contacts = await ref.read(contactKeysProvider.future).catchError((_) => const <ContactKey>[]);
  final Uint8List source;
  try {
    source = await ref.read(mailApiClientProvider).fetchEncryptedSource(
          accountId: request.accountId,
          messageId: request.messageId,
          mailbox: request.mailbox,
        );
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.unavailable);
  }
  return _decryptOffUi(source, keys, contacts);
});

// Key derivation and RSA run off the UI isolate. Top level, so the closure
// sent to the isolate holds only these values.
Future<DecryptedMail> _decryptOffUi(Uint8List source, List<MailKey> keys, List<ContactKey> contacts) =>
    Isolate.run(() => decryptMailSource(source, keys, contactKeys: contacts));

/// The icon for a signature check result (server or device).
IconData signatureIcon(String? status) => switch (status) {
      'verified' => Icons.verified,
      'invalid' || 'mismatch' => Icons.gpp_bad_outlined,
      'expired' => Icons.gpp_maybe_outlined,
      _ => Icons.verified_outlined,
    };

/// One line of signature or encryption status under the message header.
class SecurityStatus extends StatelessWidget {
  const SecurityStatus(this.icon, this.label, {super.key});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Row(
        children: [
          Icon(icon, size: 18),
          const SizedBox(width: 8),
          Expanded(child: Text(label)),
        ],
      ),
    );
  }
}

class EncryptedMessageBody extends ConsumerWidget {
  const EncryptedMessageBody({
    super.key,
    required this.accountId,
    required this.messageId,
    this.mailbox,
  });

  final String accountId;
  final String messageId;
  final String? mailbox;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final strings = ref.watch(appStringsProvider);
    final request = (accountId: accountId, messageId: messageId, mailbox: mailbox);
    return ref.watch(decryptedMailProvider(request)).when(
          data: (mail) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // The signature inside the encryption, checked on this device.
              if (mail.signature case final signature?) ...[
                SecurityStatus(
                  signatureIcon(signature.status),
                  strings.signatureStatus(signature.status, signature.signer, signature.keySource),
                ),
                const SizedBox(height: 12),
              ],
              SelectableText(mail.text),
            ],
          ),
          loading: () => Row(
            children: [
              const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 12),
              Expanded(child: Text(strings.decryptingMail)),
            ],
          ),
          error: (error, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(strings.mailCryptoError(
                  error is MailCryptoException ? error.error : MailCryptoError.damaged)),
              TextButton(
                onPressed: () => ref.invalidate(decryptedMailProvider(request)),
                child: Text(strings.decryptAgain),
              ),
            ],
          ),
        );
  }
}
