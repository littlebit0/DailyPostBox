import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_pg/dart_pg.dart';
import 'package:enough_mail/mime.dart';
import 'package:html/parser.dart' as html_parser;

import 'mail_crypto_error.dart';
import 'mail_keys.dart';
import 'smime.dart';

/// Decrypts the raw RFC 822 [source] of an S/MIME (enveloped-data) or
/// PGP/MIME (multipart/encrypted) message with this device's [keys] and
/// returns its text. Pure and synchronous, so it can run in an isolate; the
/// result is only ever held in memory.
String decryptMailSource(Uint8List source, List<MailKey> keys) {
  final MimeMessage message;
  try {
    // Saved .eml files may use bare LF; IMAP sources and the parser use CRLF.
    message = MimeMessage.parseFromData(source.contains(13)
        ? source
        : latin1.encode(latin1.decode(source).replaceAll('\n', '\r\n')));
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
  for (final part in message.allPartsFlat) {
    final type = part.mediaType.text.toLowerCase();
    if (type == 'application/pkcs7-mime' || type == 'application/x-pkcs7-mime') {
      final smimeType = part.getHeaderContentType()?.parameters['smime-type']?.toLowerCase();
      if (smimeType == 'signed-data' || smimeType == 'certs-only') continue;
      final identities = _smimeIdentities(keys);
      if (identities.isEmpty) throw const MailCryptoException(MailCryptoError.noMatchingKey);
      return _entityText(decryptCms(part.decodeContentBinary() ?? Uint8List(0), identities));
    }
    if (type == 'multipart/encrypted') {
      final armored = part.parts?.elementAtOrNull(1)?.decodeContentText();
      if (armored == null) throw const MailCryptoException(MailCryptoError.damaged);
      return _entityText(_decryptOpenPgp(armored, keys));
    }
  }
  throw const MailCryptoException(MailCryptoError.damaged);
}

List<SmimeIdentity> _smimeIdentities(List<MailKey> keys) {
  final smime = keys.where((key) => key.kind == MailKeyKind.smime).toList();
  if (smime.isEmpty) throw const MailCryptoException(MailCryptoError.noKeys);
  return [
    for (final key in smime)
      // A key that no longer reads (changed format) cannot open anything.
      if (_tryOrNull(() => readPkcs12(base64Decode(key.data), key.secret)) case final identity?) identity,
  ];
}

Uint8List _decryptOpenPgp(String armored, List<MailKey> keys) {
  final pgp = keys.where((key) => key.kind == MailKeyKind.openpgp).toList();
  if (pgp.isEmpty) throw const MailCryptoException(MailCryptoError.noKeys);
  final unlocked = [
    for (final key in pgp)
      if (_tryOrNull(() => unlockOpenPgpKey(key.data, key.secret)) case final unlockedKey?) unlockedKey,
  ];
  if (unlocked.isEmpty) throw const MailCryptoException(MailCryptoError.noMatchingKey);
  // dart_pg's armor reader does not accept the CRLF lines mail arrives with.
  final encrypted = _tryOrNull(() => OpenPGP.readEncryptedMessage(armored.replaceAll('\r\n', '\n'))) ??
      (throw const MailCryptoException(MailCryptoError.damaged));
  try {
    return OpenPGP.decryptMessage(encrypted, decryptionKeys: unlocked).literalData.binary;
  } on UnsupportedError {
    throw const MailCryptoException(MailCryptoError.unsupported);
  } on AssertionError catch (error) {
    // dart_pg reports "no key decrypts the session key" only as this text.
    throw MailCryptoException('${error.message}'.startsWith('Session key decryption failed')
        ? MailCryptoError.noMatchingKey
        : MailCryptoError.damaged);
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
}

T? _tryOrNull<T>(T Function() read) {
  try {
    return read();
  } catch (_) {
    return null;
  }
}

/// The readable text of a decrypted MIME entity, unwrapping an opaque S/MIME
/// signature (its signature is not checked on the device yet).
String _entityText(Uint8List entity) {
  var message = MimeMessage.parseFromData(entity);
  for (var depth = 0; depth < 3; depth++) {
    if (!message.mediaType.text.toLowerCase().endsWith('pkcs7-mime')) break;
    final inner = signedDataContent(message.decodeContentBinary() ?? Uint8List(0));
    if (inner == null) break;
    message = MimeMessage.parseFromData(inner);
  }
  final text = message.decodeTextPlainPart();
  if (text != null && text.trim().isNotEmpty) return text;
  // shortcut: HTML-only mail is shown as plain text, since the server-side
  // sanitizer never sees decrypted HTML; add an on-device sanitizer to render it.
  final html = message.decodeTextHtmlPart();
  return html == null ? '' : html_parser.parse(html).body?.text.trim() ?? '';
}
