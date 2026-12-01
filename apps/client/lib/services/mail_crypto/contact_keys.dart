import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_pg/dart_pg.dart';
// dart_pg exports OpenPGP but not the key type its methods return.
// ignore: implementation_imports
import 'package:dart_pg/src/common/armor.dart' show Armor;
// ignore: implementation_imports
import 'package:dart_pg/src/enum/signature_type.dart' show SignatureType;
// ignore: implementation_imports
import 'package:dart_pg/src/type/key.dart' show KeyInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/type/key_packet.dart' show KeyPacketInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/type/packet.dart' show PacketInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/type/signature_packet.dart' show SignaturePacketInterface;
// ignore: implementation_imports
import 'package:dart_pg/src/type/subkey_packet.dart' show SubkeyPacketInterface;
import 'package:enough_mail/mime.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'mail_crypto_error.dart';
import 'mail_keys.dart';
import 'smime.dart';

/// Someone else's public key (OpenPGP) or certificate (S/MIME), kept on this
/// device to encrypt mail to them.
class ContactKey {
  const ContactKey({
    required this.id,
    required this.kind,
    required this.emails,
    required this.label,
    required this.data,
  });

  final String id;
  final MailKeyKind kind;

  /// Lower-cased addresses the key or certificate names.
  final List<String> emails;
  final String label;

  /// S/MIME: the DER certificate in base64. OpenPGP: the armored public key.
  final String data;

  Map<String, Object> toJson() =>
      {'id': id, 'kind': kind.name, 'emails': emails, 'label': label, 'data': data};

  static ContactKey? fromJson(Object? json) {
    if (json is! Map) return null;
    final kind = MailKeyKind.values.where((item) => item.name == json['kind']).firstOrNull;
    final emails = json['emails'];
    final values = [json['id'], json['label'], json['data']];
    if (kind == null || emails is! List || values.any((value) => value is! String)) return null;
    return ContactKey(
      id: values[0] as String,
      kind: kind,
      emails: [for (final email in emails) if (email is String) email],
      label: values[1] as String,
      data: values[2] as String,
    );
  }
}

String _newId(int index) => '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-$index';

ContactKey _fromCertificate(SmimeCertificate certificate, int index) {
  if (certificate.modulus == null) throw const MailCryptoException(MailCryptoError.unsupported);
  return ContactKey(
    id: _newId(index),
    kind: MailKeyKind.smime,
    emails: certificate.emails,
    label: certificate.label ?? 'S/MIME',
    data: base64Encode(certificate.der),
  );
}

ContactKey _fromKey(KeyInterface key, int index) {
  if (key.getEncryptionKeyPacket() == null) throw const MailCryptoException(MailCryptoError.unsupported);
  final keyId = key.keyID.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
  final user = key.users.firstOrNull?.userID ?? '';
  return ContactKey(
    id: _newId(index),
    kind: MailKeyKind.openpgp,
    emails: [for (final user in key.users) ...emailsIn(user.userID)],
    label: user.isEmpty ? keyId : '$user · $keyId',
    data: key.armor(),
  );
}

final _pemCertificate = RegExp(r'-----BEGIN CERTIFICATE-----([\s\S]*?)-----END CERTIFICATE-----');
final _pgpPublicKey = RegExp(
    r'-----BEGIN PGP PUBLIC KEY BLOCK-----[\s\S]*?-----END PGP PUBLIC KEY BLOCK-----');

/// Contact keys in a file the user picked: PEM or DER certificates (.cer,
/// .crt, .pem) or armored OpenPGP public keys (.asc). Throws
/// [MailCryptoException].
List<ContactKey> contactKeysFromFile(Uint8List bytes) {
  final text = latin1.decode(bytes).replaceAll('\r\n', '\n');
  if (text.contains('PRIVATE KEY')) throw const MailCryptoException(MailCryptoError.notPublicKey);
  final keys = <ContactKey>[];
  try {
    for (final match in _pemCertificate.allMatches(text)) {
      final der = base64Decode(match.group(1)!.replaceAll(RegExp(r'\s'), ''));
      keys.add(_fromCertificate(SmimeCertificate.parse(der), keys.length));
    }
  } on MailCryptoException {
    rethrow;
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
  for (final match in _pgpPublicKey.allMatches(text)) {
    final Iterable<KeyInterface> found;
    try {
      found = OpenPGP.readPublicKeys(match.group(0)!);
    } catch (_) {
      throw const MailCryptoException(MailCryptoError.damaged);
    }
    for (final key in found) {
      // The saved copy (key.armor()) would no longer carry the revocation.
      if (openPgpKeyRevoked(key, match.group(0)!)) throw const MailCryptoException(MailCryptoError.revokedKey);
      keys.add(_fromKey(key, keys.length));
    }
  }
  if (keys.isNotEmpty) return keys;
  try {
    return [_fromCertificate(SmimeCertificate.parse(bytes), 0)];
  } on MailCryptoException {
    rethrow;
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
}

String _hex(List<int> bytes) => bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

/// The key a verified signature was checked with, taken from the signed
/// message [source]: [keySource] and [signerKey] come from the server's
/// check (SignatureCheck). Only that exact key is returned, never another
/// certificate or an Autocrypt header the signature does not cover; empty
/// when the message does not carry it.
List<ContactKey> contactKeysFromSignedMail(
  Uint8List source,
  String sender, {
  required String keySource,
  required String signerKey,
}) {
  final address = (emailsIn(sender).firstOrNull ?? sender).toLowerCase();
  final wanted = signerKey.toLowerCase();
  final MimeMessage message;
  try {
    message = MimeMessage.parseFromData(source);
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
  if (keySource == 'certificate') {
    for (final part in message.allPartsFlat) {
      final type = part.mediaType.text.toLowerCase();
      if (!type.endsWith('pkcs7-signature') && !type.endsWith('pkcs7-mime')) continue;
      for (final certificate in signedDataCertificates(part.decodeContentBinary() ?? Uint8List(0))) {
        if (certificate.sha256 == wanted &&
            certificate.emails.contains(address) &&
            certificate.modulus != null) {
          return [_fromCertificate(certificate, 0)];
        }
      }
    }
    return const [];
  }
  if (keySource != 'autocrypt') return const [];
  final armored = autocryptArmored(message, address);
  final key = armored == null ? null : autocryptKey(message, address);
  if (key == null || _hex(key.fingerprint) != wanted || openPgpKeyRevoked(key, armored!)) return const [];
  try {
    return [_fromKey(key, 0)];
  } on MailCryptoException {
    // A key that cannot encrypt is not worth saving.
    return const [];
  }
}

/// The OpenPGP key in the [message]'s Autocrypt header when the header names
/// [address] (lower-cased), or null.
KeyInterface? autocryptKey(MimeMessage message, String address) {
  final armored = autocryptArmored(message, address);
  if (armored == null) return null;
  try {
    return OpenPGP.readPublicKey(armored);
  } catch (_) {
    return null;
  }
}

/// The Autocrypt header's key data as an armored public key block, or null.
String? autocryptArmored(MimeMessage message, String address) {
  final autocrypt = message.getHeaderValue('autocrypt');
  if (autocrypt == null) return null;
  final fields = {
    for (final item in autocrypt.split(';'))
      if (item.indexOf('=') case final at when at > 0)
        item.substring(0, at).trim().toLowerCase(): item.substring(at + 1).trim(),
  };
  final keydata = fields['keydata'];
  if (fields['addr']?.toLowerCase() != address || keydata == null) return null;
  // Autocrypt carries the binary key; dart_pg reads armored text only.
  return '-----BEGIN PGP PUBLIC KEY BLOCK-----\n\n'
      '${keydata.replaceAll(RegExp(r'\s'), '')}\n-----END PGP PUBLIC KEY BLOCK-----\n';
}

/// Whether [key], as written in [armored], carries a valid key revocation
/// (type 0x20) right after its primary key packet. dart_pg only keeps
/// certification revocations (0x30) and drops this one when it reads a key,
/// so the original packets are read again.
bool openPgpKeyRevoked(KeyInterface key, String armored) {
  final List<PacketInterface> packets;
  try {
    packets = PacketList.decode(Armor.decode(armored).data).toList();
  } catch (_) {
    return false;
  }
  final primary = key.publicKey.keyPacket;
  final at = packets.indexWhere((packet) =>
      packet is KeyPacketInterface &&
      packet is! SubkeyPacketInterface &&
      _hex(packet.fingerprint) == _hex(primary.fingerprint));
  if (at < 0) return false;
  return packets
      .skip(at + 1)
      .takeWhile((packet) => packet is SignaturePacketInterface)
      .whereType<SignaturePacketInterface>()
      .any((signature) {
    if (signature.signatureType != SignatureType.keyRevocation) return false;
    try {
      return signature.verify(primary, primary.signBytes);
    } catch (_) {
      return false;
    }
  });
}

/// Contact keys live in the same device-only secure store as private keys.
class ContactKeyStore {
  ContactKeyStore([FlutterSecureStorage? storage]) : _storage = storage ?? mailSecureStorage;

  static const _storageKey = 'mail_contact_keys_v1';
  final FlutterSecureStorage _storage;

  Future<List<ContactKey>> load() async {
    final raw = await _storage.read(key: _storageKey);
    if (raw == null) return const [];
    return [
      for (final item in jsonDecode(raw) as List)
        if (ContactKey.fromJson(item) case final key?) key,
    ];
  }

  Future<void> save(List<ContactKey> keys) => _storage.write(
        key: _storageKey,
        value: jsonEncode([for (final key in keys) key.toJson()]),
      );
}

final contactKeyStoreProvider = Provider<ContactKeyStore>((ref) => ContactKeyStore());

class ContactKeysController extends AsyncNotifier<List<ContactKey>> {
  @override
  Future<List<ContactKey>> build() => ref.read(contactKeyStoreProvider).load();

  /// Adds [added]; a key of the same kind for the same addresses is replaced
  /// (a renewed certificate or key).
  Future<void> add(List<ContactKey> added) async {
    bool replaced(ContactKey old) => added.any((key) =>
        key.kind == old.kind &&
        (key.data == old.data || (key.emails.isNotEmpty && _sameSet(key.emails, old.emails))));
    final keys = [for (final key in await future) if (!replaced(key)) key, ...added];
    await ref.read(contactKeyStoreProvider).save(keys);
    state = AsyncData(keys);
  }

  Future<void> remove(String id) async {
    final keys = [for (final key in await future) if (key.id != id) key];
    await ref.read(contactKeyStoreProvider).save(keys);
    state = AsyncData(keys);
  }
}

bool _sameSet(List<String> a, List<String> b) => a.toSet().containsAll(b) && b.toSet().containsAll(a);

final contactKeysProvider =
    AsyncNotifierProvider<ContactKeysController, List<ContactKey>>(ContactKeysController.new);
