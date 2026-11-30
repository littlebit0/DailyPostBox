import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dart_pg/dart_pg.dart';

import 'contact_keys.dart';
import 'mail_crypto_error.dart';
import 'mail_keys.dart';
import 'smime.dart';

// Builds a signed and/or encrypted RFC 5322 message on this device, so the
// server only ever relays the finished bytes: S/MIME per RFC 8551
// (multipart/signed with a detached CMS signature, enveloped-data) and
// PGP/MIME per RFC 3156 (multipart/signed, multipart/encrypted).

/// A file attached inside the signed or encrypted part.
typedef SecureMailFile = ({String filename, String contentType, Uint8List bytes});

class SecureMailRequest {
  const SecureMailRequest({
    required this.from,
    required this.to,
    required this.subject,
    required this.body,
    required this.ownKey,
    required this.sign,
    required this.encrypt,
    this.cc = const [],
    this.bcc = const [],
    this.inReplyTo,
    this.references = const [],
    this.attachments = const [],
    this.contactKeys = const [],
    this.date,
  });

  final String from;
  final List<String> to;
  final List<String> cc;

  /// Only used to pick encryption keys; Bcc never appears in the headers.
  final List<String> bcc;
  final String subject;
  final String body;
  final String? inReplyTo;
  final List<String> references;
  final List<SecureMailFile> attachments;

  /// The sender's own key: signs, and lets the sender read the sent copy.
  final MailKey ownKey;
  final bool sign;
  final bool encrypt;
  final List<ContactKey> contactKeys;
  final DateTime? date;
}

/// Recipients (To, Cc and Bcc) with no [kind] key on this device; the
/// sender's own address is covered by [ownKey].
List<String> recipientsWithoutKey(
  Iterable<String> recipients,
  MailKey ownKey,
  List<ContactKey> contactKeys,
) {
  final missing = <String>[];
  for (final address in recipients) {
    final lower = address.toLowerCase();
    if (ownKey.emails.contains(lower)) continue;
    if (_contactKeyFor(lower, ownKey.kind, contactKeys) == null && !missing.contains(address)) {
      missing.add(address);
    }
  }
  return missing;
}

// The most recently added key wins (a renewed certificate replaces the old one).
ContactKey? _contactKeyFor(String address, MailKeyKind kind, List<ContactKey> keys) =>
    keys.reversed.where((key) => key.kind == kind && key.emails.contains(address)).firstOrNull;

final _random = Random.secure();
String _token(int bytes) =>
    [for (var i = 0; i < bytes; i++) _random.nextInt(256).toRadixString(16).padLeft(2, '0')].join();

/// The complete message, CRLF line endings, ready for SMTP as is. Pure and
/// synchronous so it can run in an isolate. Throws [MailCryptoException].
Uint8List buildSecureMail(SecureMailRequest request) {
  if (!request.sign && !request.encrypt) throw ArgumentError('Nothing to sign or encrypt');
  final recipients = [...request.to, ...request.cc, ...request.bcc];
  if (request.encrypt) {
    final missing = recipientsWithoutKey(recipients, request.ownKey, request.contactKeys);
    if (missing.isNotEmpty) throw MissingRecipientKeys(missing);
  }
  final inner = _contentEntity(request.body, request.attachments);
  final key = request.ownKey;
  final String entity;
  final extraHeaders = <String>[];
  try {
    if (key.kind == MailKeyKind.smime) {
      final identity = readPkcs12(base64Decode(key.data), key.secret);
      final own = identity.certificate ?? (throw const MailCryptoException(MailCryptoError.unsupported));
      var content = inner;
      if (request.sign) content = _smimeSigned(inner, identity, request.date);
      if (request.encrypt) {
        final certificates = [
          own,
          for (final address in recipients)
            if (!key.emails.contains(address.toLowerCase()))
              SmimeCertificate.parse(base64Decode(
                  _contactKeyFor(address.toLowerCase(), MailKeyKind.smime, request.contactKeys)!.data)),
        ];
        content = _part(
          [
            'Content-Type: application/pkcs7-mime; smime-type=enveloped-data; name="smime.p7m"',
            'Content-Transfer-Encoding: base64',
            'Content-Disposition: attachment; filename="smime.p7m"',
          ],
          _base64Lines(envelopeCms(ascii.encode(content), _unique(certificates))),
        );
      }
      entity = content;
    } else {
      final unlocked = unlockOpenPgpKey(key.data, key.secret);
      final publicKey = unlocked.publicKey;
      // Autocrypt (Level 1) carries the sender's key, which is how replies
      // can be encrypted and how the server checks the signature.
      final address = key.emails.contains(request.from.toLowerCase())
          ? request.from
          : key.emails.firstOrNull ?? request.from;
      extraHeaders.add(_foldAutocrypt('Autocrypt: addr=$address; keydata=${base64Encode(publicKey.packetList.encode())}'));
      if (request.encrypt) {
        final encryptionKeys = [
          publicKey,
          for (final address in recipients)
            if (!key.emails.contains(address.toLowerCase()))
              OpenPGP.readPublicKey(
                  _contactKeyFor(address.toLowerCase(), MailKeyKind.openpgp, request.contactKeys)!.data),
        ];
        // RFC 3156 6.2: signed and encrypted in one OpenPGP message.
        final encrypted = OpenPGP.encryptBinaryData(
          ascii.encode(inner),
          encryptionKeys: encryptionKeys,
          signingKeys: request.sign ? [unlocked] : const [],
          time: request.date,
        );
        final boundary = 'enc-${_token(12)}';
        entity = _multipart(
          'Content-Type: multipart/encrypted; protocol="application/pgp-encrypted"; boundary="$boundary"',
          boundary,
          [
            _part(['Content-Type: application/pgp-encrypted', 'Content-Description: PGP/MIME version identification'],
                'Version: 1'),
            _part([
              'Content-Type: application/octet-stream; name="encrypted.asc"',
              'Content-Description: OpenPGP encrypted message',
              'Content-Disposition: inline; filename="encrypted.asc"',
            ], _crlf(encrypted.armor()).trimRight()),
          ],
        );
      } else {
        final signature = OpenPGP.signDetached(
          OpenPGP.createLiteralMessage(Uint8List.fromList(ascii.encode(inner))),
          [unlocked],
          time: request.date,
        );
        final micalg = 'pgp-${signature.hashAlgorithms.first.name.toLowerCase()}';
        final boundary = 'sig-${_token(12)}';
        entity = _multipart(
          'Content-Type: multipart/signed; micalg=$micalg; protocol="application/pgp-signature"; boundary="$boundary"',
          boundary,
          [
            inner,
            _part([
              'Content-Type: application/pgp-signature; name="signature.asc"',
              'Content-Description: OpenPGP digital signature',
              'Content-Disposition: attachment; filename="signature.asc"',
            ], _crlf(signature.armor()).trimRight()),
          ],
        );
      }
    }
  } on MailCryptoException {
    rethrow;
  } on UnsupportedError {
    throw const MailCryptoException(MailCryptoError.unsupported);
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
  final date = request.date ?? DateTime.now();
  final domain = request.from.split('@').last;
  final headers = [
    'From: ${request.from}',
    _addressHeader('To', request.to),
    if (request.cc.isNotEmpty) _addressHeader('Cc', request.cc),
    'Subject: ${_encodeWord(request.subject)}',
    'Date: ${_rfc5322Date(date)}',
    'Message-ID: <${_token(16)}@$domain>',
    if (request.inReplyTo case final parent?) 'In-Reply-To: $parent',
    if (request.inReplyTo case final parent?)
      'References: ${[...request.references.where((id) => id != parent), parent].join('\r\n ')}',
    'MIME-Version: 1.0',
    ...extraHeaders,
  ];
  return Uint8List.fromList(ascii.encode('${headers.join('\r\n')}\r\n$entity\r\n'));
}

/// Thrown when encryption is asked for and some recipients have no key.
class MissingRecipientKeys implements Exception {
  const MissingRecipientKeys(this.addresses);
  final List<String> addresses;
}

List<SmimeCertificate> _unique(List<SmimeCertificate> certificates) {
  final seen = <String>{};
  return [
    for (final certificate in certificates)
      if (seen.add(base64Encode(certificate.der))) certificate,
  ];
}

String _smimeSigned(String inner, SmimeIdentity identity, DateTime? date) {
  final signature = signCmsDetached(Uint8List.fromList(ascii.encode(inner)), identity, time: date);
  final boundary = 'sig-${_token(12)}';
  return _multipart(
    'Content-Type: multipart/signed; protocol="application/pkcs7-signature"; micalg=sha-256; boundary="$boundary"',
    boundary,
    [
      inner,
      _part([
        'Content-Type: application/pkcs7-signature; name="smime.p7s"',
        'Content-Transfer-Encoding: base64',
        'Content-Disposition: attachment; filename="smime.p7s"',
        'Content-Description: S/MIME Cryptographic Signature',
      ], _base64Lines(signature)),
    ],
  );
}

/// The text, or the text and files in multipart/mixed. Everything is base64,
/// so no relay rewrites it (line length, trailing spaces) and breaks the signature.
String _contentEntity(String body, List<SecureMailFile> files) {
  final text = _part(
    ['Content-Type: text/plain; charset=utf-8', 'Content-Transfer-Encoding: base64'],
    _base64Lines(utf8.encode(body.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n'))),
  );
  if (files.isEmpty) return text;
  final boundary = 'mix-${_token(12)}';
  return _multipart('Content-Type: multipart/mixed; boundary="$boundary"', boundary, [
    text,
    for (final file in files)
      _part([
        'Content-Type: ${_safeType(file.contentType)};\r\n name="${_fileName(file.filename)}"',
        'Content-Transfer-Encoding: base64',
        'Content-Disposition: attachment;\r\n filename="${_fileName(file.filename)}"',
      ], _base64Lines(file.bytes)),
  ]);
}

String _part(List<String> headers, String body) => '${headers.join('\r\n')}\r\n\r\n$body';

String _multipart(String contentType, String boundary, List<String> parts) =>
    '$contentType\r\n\r\n'
    '${[for (final part in parts) '--$boundary\r\n$part\r\n'].join()}--$boundary--';

String _crlf(String text) => text.replaceAll('\r\n', '\n').replaceAll('\n', '\r\n');

String _base64Lines(List<int> bytes) {
  final encoded = base64Encode(bytes);
  return [
    for (var i = 0; i < encoded.length; i += 76)
      encoded.substring(i, min(i + 76, encoded.length)),
  ].join('\r\n');
}

// A content type from the picker, kept only if it is a plain type/subtype.
String _safeType(String type) =>
    RegExp(r'^[\w.+-]+/[\w.+-]+$').hasMatch(type) ? type : 'application/octet-stream';

String _fileName(String name) {
  final clean = name.replaceAll(RegExp(r'[\r\n"\\]'), '_');
  // Encoded words fold onto their own lines, so a long name stays under SMTP's line limit.
  return _isAscii(clean) && clean.length < 900 ? clean : _encodeWord(clean);
}

/// An address list folded after each comma once a line reaches 76
/// characters: the raw message is relayed as is, so nothing else folds it,
/// and SMTP refuses lines over 998.
String _addressHeader(String name, List<String> addresses) {
  final lines = <String>['$name:'];
  for (var i = 0; i < addresses.length; i++) {
    final item = ' ${addresses[i]}${i < addresses.length - 1 ? ',' : ''}';
    if (lines.last.length + item.length > 76 && lines.last.length > name.length + 1) {
      lines.add(item);
    } else {
      lines.last += item;
    }
  }
  return lines.join('\r\n');
}

bool _isAscii(String text) => text.codeUnits.every((unit) => unit >= 0x20 && unit < 0x7f);

/// RFC 2047 encoded words for non-ASCII text, split on character boundaries.
String _encodeWord(String text) {
  text = text.replaceAll(RegExp(r'[\r\n]+'), ' ');
  // Long ASCII is encoded too, so no header line passes SMTP's 998 limit.
  if (_isAscii(text) && text.length < 900) return text;
  final words = <String>[];
  var chunk = <int>[];
  for (final rune in text.runes) {
    final bytes = utf8.encode(String.fromCharCode(rune));
    if (chunk.length + bytes.length > 45) {
      words.add('=?UTF-8?B?${base64Encode(chunk)}?=');
      chunk = [];
    }
    chunk.addAll(bytes);
  }
  if (chunk.isNotEmpty) words.add('=?UTF-8?B?${base64Encode(chunk)}?=');
  return words.join('\r\n ');
}

/// Folds the Autocrypt key data every 76 characters.
String _foldAutocrypt(String header) {
  final at = header.indexOf('keydata=') + 'keydata='.length;
  final data = header.substring(at);
  return '${header.substring(0, at)}\r\n ${[
    for (var i = 0; i < data.length; i += 76) data.substring(i, min(i + 76, data.length)),
  ].join('\r\n ')}';
}

String _rfc5322Date(DateTime date) {
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final local = date.toLocal();
  final offset = local.timeZoneOffset;
  final sign = offset.isNegative ? '-' : '+';
  final minutes = offset.inMinutes.abs();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${days[local.weekday - 1]}, ${two(local.day)} ${months[local.month - 1]} ${local.year} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)} '
      '$sign${two(minutes ~/ 60)}${two(minutes % 60)}';
}
