import 'dart:io';
import 'dart:typed_data';

import 'package:daily_postbox/services/mail_crypto/mail_crypto_error.dart';
import 'package:daily_postbox/services/mail_crypto/mail_decryptor.dart';
import 'package:daily_postbox/services/mail_crypto/mail_keys.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

// Every key and message under test/fixtures/mail_crypto is a TEST-ONLY
// fixture, generated for these tests (LibreSSL, OpenPGP.js) with the password
// "test-only-pass". None belongs to a real person or account.
const _password = 'test-only-pass';
const _expected = '테스트 전용 암호화 메일입니다.\n두 번째 줄.';

Uint8List _fixture(String name) =>
    File('test/fixtures/mail_crypto/test-only-$name').readAsBytesSync();
String _text(String name) => String.fromCharCodes(_fixture(name));

MailCryptoError? _errorOf(void Function() action) {
  try {
    action();
  } on MailCryptoException catch (error) {
    return error.error;
  }
  return null;
}

void main() {
  final smimeKey = smimeKeyFromPkcs12(_fixture('alice-aes.p12'), _password);

  group('S/MIME', () {
    test('imports a PBES2 (AES) and a legacy (3DES, RC2) PKCS#12 file', () {
      expect(smimeKey.kind, MailKeyKind.smime);
      expect(smimeKey.label, 'alice@example.test');
      final legacy = smimeKeyFromPkcs12(_fixture('alice-legacy.p12'), _password);
      expect(legacy.label, 'alice@example.test');
    });

    test('a wrong password is reported as such', () {
      expect(_errorOf(() => smimeKeyFromPkcs12(_fixture('alice-aes.p12'), 'nope')),
          MailCryptoError.wrongPassword);
      expect(_errorOf(() => smimeKeyFromPkcs12(_fixture('alice-legacy.p12'), 'nope')),
          MailCryptoError.wrongPassword);
    });

    test('a file that is not PKCS#12 is reported as damaged', () {
      expect(_errorOf(() => smimeKeyFromPkcs12(Uint8List.fromList([1, 2, 3]), _password)),
          MailCryptoError.damaged);
    });

    for (final name in [
      'smime-aes256.eml', // AES-256-CBC, definite-length DER
      'smime-stream.eml', // AES-128-CBC, streamed BER (indefinite lengths)
      'smime-3des-two.eml', // 3DES, two recipients, ours second
      'smime-oaep-gcm.eml', // RSA-OAEP SHA-256, AES-256-GCM
    ]) {
      test('decrypts $name', () {
        expect(decryptMailSource(_fixture(name), [smimeKey]).text, _expected);
      });
    }

    test('the legacy PKCS#12 import decrypts too', () {
      final legacy = smimeKeyFromPkcs12(_fixture('alice-legacy.p12'), _password);
      expect(decryptMailSource(_fixture('smime-aes256.eml'), [legacy]).text, _expected);
    });

    test('mail for someone else reports no matching key', () {
      expect(_errorOf(() => decryptMailSource(_fixture('smime-other.eml'), [smimeKey])),
          MailCryptoError.noMatchingKey);
    });

    test('no S/MIME key on the device', () {
      final pgp = openPgpKeyFromArmored(_text('pgp-ecc.key.asc'), _password);
      expect(_errorOf(() => decryptMailSource(_fixture('smime-aes256.eml'), [pgp])),
          MailCryptoError.noKeys);
    });

    test('changed ciphertext is reported as damaged, not shown', () {
      final source = _text('smime-oaep-gcm.eml');
      final at = source.length - 40; // inside the encrypted content
      final changed = source.replaceRange(at, at + 1, source[at] == 'A' ? 'B' : 'A');
      expect(
          _errorOf(() => decryptMailSource(Uint8List.fromList(changed.codeUnits), [smimeKey])),
          MailCryptoError.damaged);
    });
  });

  group('OpenPGP', () {
    final ecc = openPgpKeyFromArmored(_text('pgp-ecc.key.asc'), _password);
    final rsa = openPgpKeyFromArmored(_text('pgp-rsa.key.asc'), _password);

    test('imports a protected private key with its passphrase', () {
      expect(ecc.kind, MailKeyKind.openpgp);
      expect(ecc.label, startsWith('Test Only Alice <alice@example.test> · '));
    });

    test('a wrong passphrase or a public key is refused', () {
      expect(_errorOf(() => openPgpKeyFromArmored(_text('pgp-ecc.key.asc'), 'nope')),
          MailCryptoError.wrongPassword);
      expect(
          _errorOf(() => openPgpKeyFromArmored(
              '-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nxx\n-----END PGP PUBLIC KEY BLOCK-----',
              _password)),
          MailCryptoError.noPrivateKey);
    });

    test('decrypts PGP/MIME to an ECC and an RSA key', () {
      expect(decryptMailSource(_fixture('pgp-ecc.eml'), [smimeKey, ecc]).text, _expected);
      expect(decryptMailSource(_fixture('pgp-rsa.eml'), [rsa, ecc]).text, _expected);
    });

    test('mail for someone else reports no matching key', () {
      expect(_errorOf(() => decryptMailSource(_fixture('pgp-other.eml'), [ecc, rsa])),
          MailCryptoError.noMatchingKey);
    });

    test('no OpenPGP key on the device', () {
      expect(_errorOf(() => decryptMailSource(_fixture('pgp-ecc.eml'), [smimeKey])),
          MailCryptoError.noKeys);
    });
  });

  test('stored keys round-trip through JSON', () {
    final copy = MailKey.fromJson(smimeKey.toJson())!;
    expect(copy.data, smimeKey.data);
    expect(copy.secret, smimeKey.secret);
    expect(MailKey.fromJson({'kind': 'other'}), isNull);
  });

  test('keys are saved in and removed from the secure store only', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    FlutterSecureStorage.setMockInitialValues({});
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final keys = container.read(mailKeysProvider.notifier);
    expect(await container.read(mailKeysProvider.future), isEmpty);
    await keys.add(smimeKey);
    final stored = await MailKeyStore().load();
    expect(stored.single.label, 'alice@example.test');
    await keys.remove(smimeKey.id);
    expect(await MailKeyStore().load(), isEmpty);
    expect(container.read(mailKeysProvider).value, isEmpty);
  });
}
