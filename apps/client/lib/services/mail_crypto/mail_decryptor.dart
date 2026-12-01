import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_pg/dart_pg.dart';
// dart_pg exports OpenPGP but not the key type its methods return.
// ignore: implementation_imports
import 'package:dart_pg/src/type/key.dart' show KeyInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/enum/signature_type.dart' show SignatureType;
// ignore: implementation_imports
import 'package:dart_pg/src/type/key_packet.dart' show KeyPacketInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/type/signature_packet.dart' show SignaturePacketInterface;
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
      // The entity may carry the sender's key as an application/pgp-keys part.
      final signature = signed == null || signed.packets.isEmpty
          ? null
          : check.openPgp(signed, literal.literalData,
              _tryOrNull(() => MimeMessage.parseFromData(literal.literalData.binary)));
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
    // A certificate for another purpose (say encryption only) vouches for no signature, as on the server.
    if (!signer.allowsEmailSigning) return _result('untrusted', sender, 'certificate');
    final signingTime = result.signingTime;
    // Not valid yet, now or when (by its own claim) it signed: untrusted, as on the server.
    if (signer.notBefore.isAfter(now) || (signingTime != null && signer.notBefore.isAfter(signingTime))) {
      return _result('untrusted', sender, 'certificate');
    }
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
    // Each key with its armored text, read again for key revocations.
    (KeyInterface, String, String, List<String>)? read(String armored, String source, List<String>? emails) {
      final key = _tryOrNull(() => OpenPGP.readPublicKey(armored));
      return key == null
          ? null
          : (key, armored, source, emails ?? [for (final user in key.users) ...emailsIn(user.userID)]);
    }

    final candidates = [
      for (final key in contactKeys)
        if (key.kind == MailKeyKind.openpgp)
          if (read(key.data, 'contact', key.emails) case final candidate?) candidate,
      if (autocryptArmored(outer, sender) case final armored?)
        if (read(armored, 'autocrypt', [sender]) case final candidate?) candidate,
      for (final part in entity?.allPartsFlat ?? const <MimePart>[])
        if (part.mediaType.text.toLowerCase() == 'application/pgp-keys')
          for (final match in _pgpPublicKeyBlock.allMatches((part.decodeContentText() ?? '').replaceAll('\r\n', '\n')))
            if (read(match.group(0)!, 'attachment', null) case final candidate?) candidate,
    ];
    var failed = false;
    for (final (key, armored, source, emails) in candidates) {
      final revoked = openPgpKeyRevoked(key, armored);
      final outcomes = [
        for (final packet in signature.packets)
          if (_openPgpOutcome(key, revoked, packet, data, now) case final outcome?) outcome,
      ];
      if (outcomes.isEmpty) continue;
      final outcome = outcomes.contains('good') ? 'good' : outcomes.contains('expired') ? 'expired' : null;
      if (outcome == null) {
        failed = true;
        continue;
      }
      if (!emails.contains(sender)) return _result('mismatch', emails.firstOrNull);
      if (outcome == 'expired') return _result('expired', sender, source);
      return source == 'contact'
          ? _result('verified', sender, source)
          : _result('untrusted', sender, source);
    }
    return _result(failed ? 'invalid' : 'unknown_signer');
  }
}

bool _verifies(SignaturePacketInterface signature, KeyPacketInterface by, List<int> bytes, [DateTime? at]) {
  try {
    return signature.verify(by, Uint8List.fromList(bytes), at);
  } catch (_) {
    return false;
  }
}

final _pgpPublicKeyBlock =
    RegExp(r'-----BEGIN PGP PUBLIC KEY BLOCK-----[\s\S]*?-----END PGP PUBLIC KEY BLOCK-----');

/// What [key] says about one OpenPGP signature [packet] over [data]: null
/// when neither its primary key nor one of its subkeys issued it; otherwise
/// good, expired, or invalid (wrong signature, unbound or non-signing
/// subkey, or a revoked key or subkey: the server's words have no "revoked").
String? _openPgpOutcome(
    KeyInterface key, bool keyRevoked, SignaturePacketInterface packet, LiteralDataInterface data, DateTime now) {
  // Checked at the signing time: dart_pg counts a signature without an
  // expiry as expired at any later time it is given.
  final signedAt = packet.creationTime;
  final primary = key.publicKey.keyPacket;
  var revoked = keyRevoked;
  final expiries = <DateTime?>[key.expirationTime, packet.expirationTime];
  final KeyPacketInterface signer;
  if (bytesEqual(packet.issuerKeyID, primary.keyID)) {
    // As OpenPGP.js on the server: the newest self-signature (primary user's,
    // else direct-key) that sets key flags must allow signing; old keys without flags may sign.
    final users = key.users.where((user) => user.isPrimary).toList();
    final selfSignatures = [
      for (final user in users.isEmpty ? key.users.take(1) : users)
        for (final item in user.selfSignatures) (item, [...primary.signBytes, ...user.userIDPacket.signBytes]),
      for (final item in key.directSignatures) (item, primary.signBytes),
    ]..sort((a, b) => b.$1.creationTime.compareTo(a.$1.creationTime));
    final flags = [
      for (final (item, bytes) in selfSignatures)
        if (_verifies(item, primary, bytes)) item.getSubpacket<KeyFlags>(),
    ].nonNulls.firstOrNull;
    if (flags != null && !flags.isSignData) return 'invalid';
    signer = primary;
  } else {
    final subkey = key.subkeys.where((item) => bytesEqual(item.keyID, packet.issuerKeyID)).firstOrNull;
    if (subkey == null) return null;
    final bound = [...primary.signBytes, ...subkey.keyPacket.signBytes];
    // RFC 9580 5.2.1: bound by the primary key when it signed, flagged for
    // signing, and with the subkey's own back-signature (0x19), so no key can
    // claim someone else's signing subkey.
    final binding = subkey.bindingSignatures.where((item) {
      final back = item.getSubpacket<EmbeddedSignature>()?.data;
      if (back == null || !_verifies(item, primary, bound, signedAt)) return false;
      final backSignature = _tryOrNull(() => SignaturePacket.fromBytes(back));
      return backSignature != null &&
          backSignature.signatureType == SignatureType.keyBinding &&
          _verifies(backSignature, subkey.keyPacket, bound, signedAt);
    }).firstOrNull;
    if (binding == null || !subkey.isSigningKey) return 'invalid';
    revoked = revoked || subkey.revocationSignatures.any((item) => _verifies(item, primary, bound));
    expiries.add(subkey.expirationTime);
    signer = subkey.keyPacket;
  }
  if (!_verifies(packet, signer, data.signBytes, signedAt) || revoked) return 'invalid';
  final expired = expiries.any((expiry) => expiry != null && (expiry.isBefore(now) || expiry.isBefore(signedAt)));
  return expired ? 'expired' : 'good';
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
