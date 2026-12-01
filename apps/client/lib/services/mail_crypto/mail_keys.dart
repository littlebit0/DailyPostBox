import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_pg/dart_pg.dart';
// dart_pg exports OpenPGP but not the key type its methods return.
// ignore: implementation_imports
import 'package:dart_pg/src/type/private_key.dart' show PrivateKeyInterface;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'mail_crypto_error.dart';
import 'smime.dart';

enum MailKeyKind { smime, openpgp }

/// A private key imported on this device for reading encrypted mail.
class MailKey {
  const MailKey({
    required this.id,
    required this.kind,
    required this.label,
    required this.data,
    required this.secret,
    this.emails = const [],
  });

  final String id;
  final MailKeyKind kind;

  /// Who the key belongs to, for the key list.
  final String label;

  /// S/MIME: the PKCS#12 file in base64. OpenPGP: the armored private key.
  final String data;

  /// The file's password or the key's passphrase; empty for an unprotected key.
  final String secret;

  /// Lower-cased addresses the key belongs to, to match it to an account.
  final List<String> emails;

  Map<String, Object> toJson() => {
        'id': id,
        'kind': kind.name,
        'label': label,
        'data': data,
        'secret': secret,
        'emails': emails,
      };

  static MailKey? fromJson(Object? json) {
    if (json is! Map) return null;
    final kind = MailKeyKind.values.where((item) => item.name == json['kind']).firstOrNull;
    final values = [json['id'], json['label'], json['data'], json['secret']];
    if (kind == null || values.any((value) => value is! String)) return null;
    return MailKey(
      id: values[0] as String,
      kind: kind,
      label: values[1] as String,
      data: values[2] as String,
      secret: values[3] as String,
      // Keys saved before addresses were stored: the label holds the address.
      emails: json['emails'] is List
          ? [for (final email in json['emails'] as List) if (email is String) email]
          : emailsIn(values[1] as String),
    );
  }
}

/// Lower-cased email addresses found in [text] (user IDs, labels).
List<String> emailsIn(String text) => [
      for (final match in RegExp(r'[^\s<>@,;]+@[^\s<>@,;]+').allMatches(text))
        match.group(0)!.toLowerCase(),
    ];

/// Checks a PKCS#12 file and its password; throws [MailCryptoException].
MailKey smimeKeyFromPkcs12(Uint8List bytes, String password) {
  final identity = readPkcs12(bytes, password);
  return MailKey(
    id: _newId(),
    kind: MailKeyKind.smime,
    label: identity.label,
    data: base64Encode(bytes),
    secret: password,
    emails: identity.emails,
  );
}

/// Checks an armored OpenPGP private key and its passphrase; throws
/// [MailCryptoException].
MailKey openPgpKeyFromArmored(String armored, String passphrase) {
  armored = armored.replaceAll('\r\n', '\n').trim();
  if (armored.contains('BEGIN PGP PUBLIC KEY BLOCK')) {
    throw const MailCryptoException(MailCryptoError.noPrivateKey);
  }
  final key = unlockOpenPgpKey(armored, passphrase);
  final keyId = key.keyID.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join().toUpperCase();
  final user = key.users.firstOrNull?.userID ?? '';
  return MailKey(
    id: _newId(),
    kind: MailKeyKind.openpgp,
    label: user.isEmpty ? keyId : '$user · $keyId',
    data: armored,
    secret: passphrase,
    emails: [for (final user in key.users) ...emailsIn(user.userID)],
  );
}

/// The unlocked private key, able to decrypt; throws [MailCryptoException].
PrivateKeyInterface unlockOpenPgpKey(String armored, String passphrase) {
  final PrivateKeyInterface key;
  try {
    key = OpenPGP.readPrivateKey(armored);
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
  final PrivateKeyInterface unlocked;
  try {
    unlocked = key.isDecrypted ? key : key.decrypt(passphrase);
  } on UnsupportedError {
    throw const MailCryptoException(MailCryptoError.unsupported);
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.wrongPassword);
  }
  try {
    unlocked.getDecryptionKeyPacket();
  } catch (_) {
    // A signing-only key cannot open mail.
    throw const MailCryptoException(MailCryptoError.unsupported);
  }
  return unlocked;
}

String _newId() => DateTime.now().microsecondsSinceEpoch.toRadixString(36);

/// The platform secure store that holds mail keys.
final mailSecureStorage = FlutterSecureStorage(
  // This device only: no iCloud Keychain sync, no restore onto another device.
  iOptions: const IOSOptions(accessibility: KeychainAccessibility.unlocked_this_device),
  // The legacy keychain needs no keychain-access-groups entitlement or
  // provisioning profile, which ad-hoc signed macOS builds lack.
  // No accessibility attribute either: the legacy keychain answers a lookup
  // that carries one with -34018 instead of "not found" before the first save.
  mOptions: Platform.isMacOS
      ? const MacOsOptions(usesDataProtectionKeychain: false, accessibility: null)
      : MacOsOptions.defaultOptions,
);

/// Keys live only in the platform secure store (Keychain, Android Keystore),
/// never in a file, a backup or on the server.
class MailKeyStore {
  MailKeyStore([FlutterSecureStorage? storage]) : _storage = storage ?? mailSecureStorage;

  static const _storageKey = 'mail_private_keys_v1';

  final FlutterSecureStorage _storage;

  Future<List<MailKey>> load() async {
    final raw = await _storage.read(key: _storageKey);
    if (raw == null) return const [];
    return [
      for (final item in jsonDecode(raw) as List)
        if (MailKey.fromJson(item) case final key?) key,
    ];
  }

  Future<void> save(List<MailKey> keys) => _storage.write(
        key: _storageKey,
        value: jsonEncode([for (final key in keys) key.toJson()]),
      );
}

final mailKeyStoreProvider = Provider<MailKeyStore>((ref) => MailKeyStore());

class MailKeysController extends AsyncNotifier<List<MailKey>> {
  @override
  Future<List<MailKey>> build() => ref.read(mailKeyStoreProvider).load();

  Future<void> add(MailKey key) async {
    final keys = [...await future, key];
    await ref.read(mailKeyStoreProvider).save(keys);
    state = AsyncData(keys);
  }

  Future<void> remove(String id) async {
    final keys = [for (final key in await future) if (key.id != id) key];
    await ref.read(mailKeyStoreProvider).save(keys);
    state = AsyncData(keys);
  }
}

final mailKeysProvider =
    AsyncNotifierProvider<MailKeysController, List<MailKey>>(MailKeysController.new);
