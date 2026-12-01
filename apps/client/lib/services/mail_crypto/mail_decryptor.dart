import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_pg/dart_pg.dart';
// dart_pg exports OpenPGP but not the key type its methods return.
// ignore: implementation_imports
import 'package:dart_pg/src/type/key.dart' show KeyInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/type/literal_data.dart' show LiteralDataInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/type/literal_message.dart' show LiteralMessageInterface, SignatureInterface, SignedMessageInterface;
import 'package:enough_mail/mime.dart';
import 'package:html/parser.dart' as html_parser;

import 'ber.dart';
import 'contact_keys.dart';
import 'mail_crypto_error.dart';
import 'mail_keys.dart';
import 'smime.dart';

/// A signature found inside a decrypted message, checked on this device.
/// [status] uses the words of the server's check (SignatureCheck):
/// verified, invalid, mismatch, untrusted, expired, unknown_signer,
/// unsupported. [keySource] is the key it was checked with: `contact` (a key
/// the user saved), `certificate` (an S/MIME certificate in the message),
/// `autocrypt` or `attachment` (an OpenPGP key in the message).
typedef InnerSignature = ({String status, String? signer, String? keySource});

/// The decrypted text, and the signature inside the encryption if there is one.
typedef DecryptedMail = ({String text, InnerSignature? signature});

/// Decrypts the raw RFC 822 [source] of an S/MIME (enveloped-data) or
/// PGP/MIME (multipart/encrypted) message with this device's [keys], and
/// checks a signature inside it against [contactKeys] and the keys the
/// message carries. Pure and synchronous, so it can run in an isolate; the
/// result is only ever held in memory.
DecryptedMail decryptMailSource(
  Uint8List source,
  List<MailKey> keys, {
  List<ContactKey> contactKeys = const [],
  DateTime? now,
}) {
  final MimeMessage message;
  try {
    // Saved .eml files may use bare LF; IMAP sources and the parser use CRLF.
    message = MimeMessage.parseFromData(source.contains(13)
        ? source
        : latin1.encode(latin1.decode(source).replaceAll('\n', '\r\n')));
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
  final check = _SignatureCheck(
    message,
    (message.from?.firstOrNull?.email ?? '').toLowerCase(),
    contactKeys,
    now ?? DateTime.now(),
  );
  for (final part in message.allPartsFlat) {
    final type = part.mediaType.text.toLowerCase();
    if (type == 'application/pkcs7-mime' || type == 'application/x-pkcs7-mime') {
      final smimeType = part.getHeaderContentType()?.parameters['smime-type']?.toLowerCase();
      if (smimeType == 'signed-data' || smimeType == 'certs-only') continue;
      final identities = _smimeIdentities(keys);
      if (identities.isEmpty) throw const MailCryptoException(MailCryptoError.noMatchingKey);
      return _readEntity(decryptCms(part.decodeContentBinary() ?? Uint8List(0), identities), check, null);
    }
    if (type == 'multipart/encrypted') {
      final armored = part.parts?.elementAtOrNull(1)?.decodeContentText();
      if (armored == null) throw const MailCryptoException(MailCryptoError.damaged);
      final literal = _decryptOpenPgp(armored, keys);
      // RFC 3156 6.2: signed and encrypted as one OpenPGP message.
      final signed = literal is SignedMessageInterface ? (literal as SignedMessageInterface).signature : null;
      final signature =
          signed == null || signed.packets.isEmpty ? null : check.openPgp(signed, literal.literalData, null);
      return _readEntity(literal.literalData.binary, check, signature);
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

LiteralMessageInterface _decryptOpenPgp(String armored, List<MailKey> keys) {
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
    return OpenPGP.decryptMessage(encrypted, decryptionKeys: unlocked);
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

/// The readable text of a decrypted MIME entity and its signature: an
/// opaque S/MIME signed-data wrapper or a multipart/signed entity (S/MIME,
/// or PGP/MIME signed then encrypted, RFC 3156 6.1).
DecryptedMail _readEntity(Uint8List entity, _SignatureCheck check, InnerSignature? signature) {
  var raw = entity;
  var message = MimeMessage.parseFromData(raw);
  for (var depth = 0; depth < 3; depth++) {
    if (!message.mediaType.text.toLowerCase().endsWith('pkcs7-mime')) break;
    final blob = message.decodeContentBinary() ?? Uint8List(0);
    final inner = signedDataContent(blob);
    if (inner == null) break;
    signature ??= check.smime(blob, null);
    raw = inner;
    message = MimeMessage.parseFromData(raw);
  }
  if (message.mediaType.text.toLowerCase() == 'multipart/signed') {
    signature ??= check.detached(raw, message);
  }
  final text = message.decodeTextPlainPart();
  if (text != null && text.trim().isNotEmpty) return (text: text, signature: signature);
  // shortcut: HTML-only mail is shown as plain text, since the server-side
  // sanitizer never sees decrypted HTML; add an on-device sanitizer to render it.
  final html = message.decodeTextHtmlPart();
  return (text: html == null ? '' : html_parser.parse(html).body?.text.trim() ?? '', signature: signature);
}

/// Checks signatures inside one decrypted message, sent by [sender].
class _SignatureCheck {
  _SignatureCheck(this.outer, this.sender, this.contactKeys, this.now);

  final MimeMessage outer;
  final String sender;
  final List<ContactKey> contactKeys;
  final DateTime now;

  InnerSignature _result(String status, [String? signer, String? keySource]) =>
      (status: status, signer: signer, keySource: keySource);

  /// A multipart/signed [message] whose exact bytes are [raw].
  InnerSignature detached(Uint8List raw, MimeMessage message) {
    final contentType = message.getHeaderContentType();
    final protocol = contentType?.parameters['protocol']?.toLowerCase();
    final boundary = contentType?.boundary;
    final parts = message.parts ?? const <MimePart>[];
    final signed = boundary == null ? null : _signedPart(raw, boundary);
    // RFC 1847: exactly the signed part and the signature, of the named type.
    if (signed == null || parts.length != 2 || parts[1].mediaType.text.toLowerCase() != protocol) {
      return _result('invalid');
    }
    switch (protocol) {
      case 'application/pkcs7-signature' || 'application/x-pkcs7-signature':
        return smime(parts[1].decodeContentBinary() ?? Uint8List(0), signed);
      case 'application/pgp-signature':
        try {
          final armored = (parts[1].decodeContentText() ?? '').replaceAll('\r\n', '\n');
          final literal = OpenPGP.createLiteralMessage(signed);
          return openPgp(OpenPGP.readSignature(armored), literal.literalData, message);
        } catch (_) {
          return _result('invalid');
        }
      default:
        return _result('unsupported');
    }
  }

  /// A CMS SignedData [blob]: opaque, or the signature over [detached].
  InnerSignature smime(Uint8List blob, Uint8List? detached) {
    final saved = [
      for (final key in contactKeys)
        if (key.kind == MailKeyKind.smime)
          if (_tryOrNull(() => SmimeCertificate.parse(base64Decode(key.data))) case final certificate?)
            certificate,
    ];
    final SmimeSignature result;
    try {
      result = verifySignedData(blob, detached: detached, known: saved);
    } on MailCryptoException catch (error) {
      return _result(error.error == MailCryptoError.unsupported ? 'unsupported' : 'invalid');
    } catch (_) {
      return _result('invalid');
    }
    final signer = result.signer;
    if (result.valid == false) return _result('invalid');
    if (result.valid == null || signer == null) return _result('unknown_signer');
    if (!signer.emails.contains(sender)) return _result('mismatch', signer.label);
    final signingTime = result.signingTime;
    if (signer.notAfter.isBefore(now) || (signingTime != null && signer.notAfter.isBefore(signingTime))) {
      return _result('expired', sender, 'certificate');
    }
    // No trusted roots on the device: only a certificate the user saved vouches for the sender.
    final known = saved.any((certificate) => bytesEqual(certificate.der, signer.der));
    return known ? _result('verified', sender, 'contact') : _result('untrusted', sender, 'certificate');
  }

  /// An OpenPGP [signature] over [data], checked with the user's saved keys
  /// first, then the keys the message carries (Autocrypt header, or
  /// application/pgp-keys parts of the decrypted [entity]).
  InnerSignature openPgp(SignatureInterface signature, LiteralDataInterface data, MimeMessage? entity) {
    final candidates = <(KeyInterface, String, List<String>)>[
      for (final key in contactKeys)
        if (key.kind == MailKeyKind.openpgp)
          if (_tryOrNull(() => OpenPGP.readPublicKey(key.data)) case final publicKey?)
            (publicKey, 'contact', key.emails),
      if (autocryptKey(outer, sender) case final publicKey?) (publicKey, 'autocrypt', [sender]),
      for (final part in entity?.allPartsFlat ?? const <MimePart>[])
        if (part.mediaType.text.toLowerCase() == 'application/pgp-keys')
          for (final publicKey in _tryOrNull(() => OpenPGP.readPublicKeys(
                  (part.decodeContentText() ?? '').replaceAll('\r\n', '\n'))) ??
              const <KeyInterface>[])
            (publicKey, 'attachment', [for (final user in publicKey.users) ...emailsIn(user.userID)]),
    ];
    var failed = false;
    for (final (key, source, emails) in candidates) {
      // shortcut: dart_pg matches the primary key only, so a signature made
      // by a signing subkey reads as unknown_signer; match subkeys when one appears.
      // Each packet is checked at its own signing time: dart_pg counts a
      // signature without an expiry as expired at any later time it is given.
      final good = [
        for (final packet in signature.packets)
          ...?_tryOrNull(() => Signature([packet]).verify([key], data, packet.creationTime)),
      ];
      if (good.isEmpty) continue;
      final verified = good.where((result) => result.isVerified).firstOrNull?.signaturePacket;
      if (verified == null) {
        failed = true;
        continue;
      }
      if (!emails.contains(sender)) return _result('mismatch', emails.firstOrNull);
      final keyExpiry = key.expirationTime;
      final signatureExpiry = verified.expirationTime;
      if ((keyExpiry != null && (keyExpiry.isBefore(now) || keyExpiry.isBefore(verified.creationTime))) ||
          (signatureExpiry != null && signatureExpiry.isBefore(now))) {
        return _result('expired', sender, source);
      }
      return source == 'contact'
          ? _result('verified', sender, source)
          : _result('untrusted', sender, source);
    }
    return _result(failed ? 'invalid' : 'unknown_signer');
  }
}

/// The first part of a multipart/signed entity exactly as sent: the bytes
/// between the first delimiter line and the line break before the next.
Uint8List? _signedPart(Uint8List raw, String boundary) {
  final text = latin1.decode(raw);
  final body = RegExp(r'\r?\n\r?\n').firstMatch(text);
  if (body == null) return null;
  final delimiter = RegExp('(?:^|\\r?\\n)--${RegExp.escape(boundary)}(--)?[ \\t]*(?=\\r?\\n|\$)');
  final marks = delimiter.allMatches(text, body.start).take(2).toList();
  if (marks.length < 2 || marks[0].group(1) != null) return null;
  var start = marks[0].end;
  if (text.startsWith('\r\n', start)) {
    start += 2;
  } else if (text.startsWith('\n', start)) {
    start += 1;
  }
  return latin1.encode(text.substring(start, marks[1].start));
}
