import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/i18n/language_controller.dart';
import '../../services/mail_api_client.dart';
import '../../services/mail_crypto/mail_crypto_error.dart';
import '../../services/mail_crypto/mail_decryptor.dart';
import '../../services/mail_crypto/mail_keys.dart';

typedef EncryptedMessageRequest = ({String accountId, String messageId, String? mailbox});

/// The decrypted text of an encrypted message. Kept in memory only while the
/// message is open (autoDispose); never written to the mail cache or sent anywhere.
final decryptedMailProvider =
    FutureProvider.autoDispose.family<String, EncryptedMessageRequest>((ref, request) async {
  final keys = await ref.read(mailKeysProvider.future);
  if (keys.isEmpty) throw const MailCryptoException(MailCryptoError.noKeys);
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
  return _decryptOffUi(source, keys);
});

// Key derivation and RSA run off the UI isolate. Top level, so the closure
// sent to the isolate holds only these two values.
Future<String> _decryptOffUi(Uint8List source, List<MailKey> keys) =>
    Isolate.run(() => decryptMailSource(source, keys));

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
          data: (text) => SelectableText(text),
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
