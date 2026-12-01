import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daily_postbox/services/mail_crypto/contact_keys.dart';
import 'package:daily_postbox/services/mail_crypto/mail_composer.dart';
import 'package:daily_postbox/services/mail_crypto/mail_crypto_error.dart';
import 'package:daily_postbox/services/mail_crypto/mail_decryptor.dart';
import 'package:daily_postbox/services/mail_crypto/mail_keys.dart';
import 'package:daily_postbox/services/mail_crypto/smime.dart';
import 'package:dart_pg/dart_pg.dart';
import 'package:flutter_test/flutter_test.dart';

// Every key and message under test/fixtures/mail_crypto is a TEST-ONLY
// fixture with the password "test-only-pass"; none belongs to a real person.
// The test-only-smime-signed-*.eml messages were signed by Alice with
// LibreSSL and encrypted to her: -pss (opaque signed-data, RSA-PSS SHA-384,
// signer named by subjectKeyIdentifier, alice-ca.p12), -sha1 (multipart/signed,
// PKCS#1 v1.5, no signed attributes), -tampered (multipart/signed SHA-512,
// text changed after signing), -carol-ku / -carol-eku (signed by a saved
// certificate whose Key Usage allows encryption only, or whose Extended Key
// Usage is TLS client authentication), -dave-not-yet (signed in 2026 by a
// certificate valid from 2030). The test-only-pgp-subkey* files were made
// with OpenPGP.js: a certify-only primary key with a signing subkey and an
// encryption subkey, mail signed by that subkey and encrypted to Bob, and the
// same key with its signing subkey or itself revoked; -expired has a signing
// subkey valid for one hour from 2026-01-01, used ten minutes in; -late has
// one used at 02:00, after it expired. -certify-only is a primary key whose
// flags allow certifying only, with an encryption subkey, signing mail itself.
const _password = 'test-only-pass';
const _body = '테스트 전용 서명·암호화 메일입니다.\n두 번째 줄.';

Uint8List _fixture(String name) =>
    File('test/fixtures/mail_crypto/test-only-$name').readAsBytesSync();
String _text(String name) => String.fromCharCodes(_fixture(name));

final _alice = smimeKeyFromPkcs12(_fixture('alice-aes.p12'), _password);
final _aliceCa = smimeKeyFromPkcs12(_fixture('alice-ca.p12'), _password);
final _bob = smimeKeyFromPkcs12(_fixture('bob.p12'), _password);
final _bobCert = contactKeysFromFile(_fixture('bob.pem'));
final _pgpAlice = openPgpKeyFromArmored(_text('pgp-ecc.key.asc'), _password);
final _pgpBob = openPgpKeyFromArmored(_text('pgp-bob.key.asc'), _password);

List<ContactKey> _certOf(MailKey key) => contactKeysFromFile(
    readPkcs12(base64Decode(key.data), key.secret).certificate!.der);
List<ContactKey> _publicOf(MailKey key) => contactKeysFromFile(
    Uint8List.fromList(utf8.encode(unlockOpenPgpKey(key.data, key.secret).publicKey.armor())));

Uint8List _build(MailKey own, List<ContactKey> contacts, {bool sign = true}) =>
    buildSecureMail(SecureMailRequest(
      from: 'alice@example.test',
      to: ['bob@example.test'],
      subject: '안쪽 서명 테스트',
      body: _body,
      ownKey: own,
      sign: sign,
      encrypt: true,
      contactKeys: contacts,
    ));

Uint8List _replace(Uint8List raw, Pattern from, String to) =>
    Uint8List.fromList(latin1.encode(latin1.decode(raw).replaceFirst(from, to)));

InnerSignature? _check(Uint8List raw, MailKey key, {List<ContactKey> contacts = const [], DateTime? now}) {
  final mail = decryptMailSource(raw, [key], contactKeys: contacts, now: now);
  expect(mail.text, contains('두 번째 줄'));
  return mail.signature;
}

/// PGP/MIME signed then encrypted (RFC 3156 6.1): a multipart/signed entity
/// inside multipart/encrypted. [shown] replaces the signed text after signing.
Uint8List _pgpSignedThenEncrypted({String? shown}) {
  final alice = unlockOpenPgpKey(_pgpAlice.data, _pgpAlice.secret);
  final bob = unlockOpenPgpKey(_pgpBob.data, _pgpBob.secret).publicKey;
  String part(String text) =>
      'Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n'
      '${base64Encode(utf8.encode(text))}';
  final signed = part(_body);
  final signature = OpenPGP.signDetached(
      OpenPGP.createLiteralMessage(Uint8List.fromList(ascii.encode(signed))), [alice]);
  final entity = 'Content-Type: multipart/signed; micalg=pgp-sha256; '
      'protocol="application/pgp-signature"; boundary="sig"\r\n\r\n'
      '--sig\r\n${shown == null ? signed : part(shown)}\r\n'
      '--sig\r\nContent-Type: application/pgp-signature\r\n\r\n'
      '${signature.armor().replaceAll('\n', '\r\n')}\r\n--sig--\r\n';
  final encrypted =
      OpenPGP.encryptBinaryData(Uint8List.fromList(ascii.encode(entity)), encryptionKeys: [bob]);
  return Uint8List.fromList(ascii.encode('From: alice@example.test\r\nTo: bob@example.test\r\n'
      'Subject: test only\r\nMIME-Version: 1.0\r\n'
      'Content-Type: multipart/encrypted; protocol="application/pgp-encrypted"; boundary="enc"\r\n\r\n'
      '--enc\r\nContent-Type: application/pgp-encrypted\r\n\r\nVersion: 1\r\n'
      '--enc\r\nContent-Type: application/octet-stream\r\n\r\n'
      '${encrypted.armor().replaceAll('\n', '\r\n')}\r\n--enc--\r\n'));
}

void main() {
  group('S/MIME signed then encrypted (composer round trip)', () {
    final raw = _build(_alice, _bobCert);

    test('a certificate the user saved: verified', () {
      expect(_check(raw, _bob, contacts: [..._bobCert, ..._certOf(_alice)]),
          (status: 'verified', signer: 'alice@example.test', keySource: 'contact'));
    });

    test('a good signature without a saved certificate: untrusted', () {
      expect(_check(raw, _bob, contacts: _bobCert),
          (status: 'untrusted', signer: 'alice@example.test', keySource: 'certificate'));
    });

    test('an expired certificate: expired', () {
      expect(_check(raw, _bob, contacts: _certOf(_alice), now: DateTime.utc(2040))?.status, 'expired');
    });

    test('signed by someone other than the sender: mismatch', () {
      final forged = _replace(raw, 'From: alice@example.test', 'From: mallory@example.test');
      expect(_check(forged, _bob)?.status, 'mismatch');
    });

    test('encrypted only: no signature to show', () {
      expect(_check(_build(_alice, _bobCert, sign: false), _bob), isNull);
    });
  });

  group('S/MIME from another sender', () {
    test('opaque signed-data, RSA-PSS SHA-384, signer by key identifier', () {
      final raw = _fixture('smime-signed-pss.eml');
      expect(_check(raw, _alice)?.status, 'untrusted');
      expect(_check(raw, _alice, contacts: _certOf(_aliceCa))?.status, 'verified');
      // A different saved certificate for the same address does not vouch for it.
      expect(_check(raw, _alice, contacts: _certOf(_alice))?.status, 'untrusted');
    });

    test('multipart/signed, SHA-1, no signed attributes', () {
      expect(_check(_fixture('smime-signed-sha1.eml'), _alice, contacts: _certOf(_alice))?.status,
          'verified');
    });

    test('text changed after signing: invalid', () {
      expect(_check(_fixture('smime-signed-tampered.eml'), _alice, contacts: _certOf(_alice))?.status,
          'invalid');
    });

    test('a saved certificate not valid yet, now or when it signed: untrusted, as on the server', () {
      final saved = contactKeysFromFile(_fixture('dave-not-yet.pem'));
      final raw = _fixture('smime-signed-dave-not-yet.eml');
      for (final now in [null, DateTime.utc(2031)]) {
        expect(_check(raw, _alice, contacts: saved, now: now),
            (status: 'untrusted', signer: 'dave@example.test', keySource: 'certificate'),
            reason: '$now');
      }
    });

    test('a saved certificate not allowed for signing mail: untrusted, as on the server', () {
      for (final usage in ['ku', 'eku']) {
        final saved = contactKeysFromFile(_fixture('carol-$usage.pem'));
        expect(_check(_fixture('smime-signed-carol-$usage.eml'), _alice, contacts: saved),
            (status: 'untrusted', signer: 'carol@example.test', keySource: 'certificate'),
            reason: usage);
      }
    });
  });

  group('OpenPGP signed and encrypted (composer round trip)', () {
    final raw = _build(_pgpAlice, _publicOf(_pgpBob));

    test('a key the user saved: verified', () {
      expect(_check(raw, _pgpBob, contacts: _publicOf(_pgpAlice)),
          (status: 'verified', signer: 'alice@example.test', keySource: 'contact'));
    });

    test('only the Autocrypt key in the mail: untrusted', () {
      expect(_check(raw, _pgpBob),
          (status: 'untrusted', signer: 'alice@example.test', keySource: 'autocrypt'));
    });

    test('only a key attached inside the encryption: untrusted', () {
      final public = unlockOpenPgpKey(_pgpAlice.data, _pgpAlice.secret).publicKey.armor();
      final raw = buildSecureMail(SecureMailRequest(
        from: 'alice@example.test',
        to: ['bob@example.test'],
        subject: '첨부 키 테스트',
        body: _body,
        ownKey: _pgpAlice,
        sign: true,
        encrypt: true,
        contactKeys: _publicOf(_pgpBob),
        attachments: [
          (filename: 'alice.asc', contentType: 'application/pgp-keys', bytes: Uint8List.fromList(utf8.encode(public))),
        ],
      ));
      final withoutHeader = _replace(raw, RegExp(r'Autocrypt:[^\r]*(\r\n [^\r]*)*\r\n'), '');
      expect(_check(withoutHeader, _pgpBob),
          (status: 'untrusted', signer: 'alice@example.test', keySource: 'attachment'));
    });

    test('no key to check with: unknown signer', () {
      final stripped = _replace(raw, RegExp(r'Autocrypt:[^\r]*(\r\n [^\r]*)*\r\n'), '');
      expect(_check(stripped, _pgpBob)?.status, 'unknown_signer');
    });

    test('an expired key: expired', () {
      final short = OpenPGP.generateKey(['Test Only Alice <alice@example.test>'], _password,
          type: KeyType.ecc, curve: Ecc.ed25519, keyExpiry: 3600);
      final own = openPgpKeyFromArmored(short.armor(), _password);
      final signed = _build(own, _publicOf(_pgpBob));
      expect(_check(signed, _pgpBob, contacts: _publicOf(own))?.status, 'verified');
      expect(
          _check(signed, _pgpBob,
                  contacts: _publicOf(own), now: DateTime.now().add(const Duration(hours: 2)))
              ?.status,
          'expired');
    });

    test('encrypted only: no signature to show', () {
      expect(_check(_build(_pgpAlice, _publicOf(_pgpBob), sign: false), _pgpBob), isNull);
    });
  });

  group('PGP/MIME signed then encrypted', () {
    test('a saved key: verified', () {
      expect(_check(_pgpSignedThenEncrypted(), _pgpBob, contacts: _publicOf(_pgpAlice))?.status,
          'verified');
    });

    test('text changed after signing: invalid', () {
      final raw = _pgpSignedThenEncrypted(shown: '바뀐 본문입니다.\n두 번째 줄.');
      expect(_check(raw, _pgpBob, contacts: _publicOf(_pgpAlice))?.status, 'invalid');
    });
  });

  group('OpenPGP signed by a signing subkey', () {
    List<ContactKey> saved(String name) => [
          ContactKey(
              id: name,
              kind: MailKeyKind.openpgp,
              emails: const ['alice@example.test'],
              label: name,
              data: _text(name)),
        ];
    final key = saved('pgp-subkey.pub.asc');

    test('signed and encrypted together, a saved key: verified', () {
      expect(_check(_fixture('pgp-subkey.eml'), _pgpBob, contacts: key),
          (status: 'verified', signer: 'alice@example.test', keySource: 'contact'));
      // Without the key the subkey is not anyone's.
      expect(_check(_fixture('pgp-subkey.eml'), _pgpBob)?.status, 'unknown_signer');
    });

    test('PGP/MIME signed then encrypted: verified, and invalid when changed', () {
      expect(_check(_fixture('pgp-subkey-signed.eml'), _pgpBob, contacts: key)?.status, 'verified');
      expect(_check(_fixture('pgp-subkey-tampered.eml'), _pgpBob, contacts: key)?.status, 'invalid');
    });

    test('a revoked key is refused when saved from a file', () {
      MailCryptoError? errorOf(String name) {
        try {
          contactKeysFromFile(_fixture(name));
        } on MailCryptoException catch (error) {
          return error.error;
        }
        return null;
      }

      expect(errorOf('pgp-subkey-revoked-key.pub.asc'), MailCryptoError.revokedKey);
      expect(errorOf('pgp-subkey.pub.asc'), isNull);
      // Saved through the import path, the key still checks the mail.
      expect(_check(_fixture('pgp-subkey.eml'), _pgpBob, contacts: contactKeysFromFile(_fixture('pgp-subkey.pub.asc')))
          ?.status, 'verified');
    });

    test('a certify-only primary key cannot sign: invalid, as on the server', () {
      // Saved through the import path (it has an encryption subkey).
      final saved = contactKeysFromFile(_fixture('pgp-certify-only.pub.asc'));
      expect(_check(_fixture('pgp-certify-only.eml'), _pgpBob, contacts: saved)?.status, 'invalid');
    });

    test('a revoked signing subkey or key: invalid', () {
      for (final name in ['pgp-subkey-revoked-subkey.pub.asc', 'pgp-subkey-revoked-key.pub.asc']) {
        expect(_check(_fixture('pgp-subkey.eml'), _pgpBob, contacts: saved(name))?.status, 'invalid',
            reason: name);
      }
    });

    test('an expired signing subkey: expired', () {
      expect(
          _check(_fixture('pgp-subkey-expired.eml'), _pgpBob, contacts: saved('pgp-subkey-expired.pub.asc'))
              ?.status,
          'expired');
    });

    test('a subkey that had already expired when it signed: expired, as on the server', () {
      expect(_check(_fixture('pgp-subkey-late.eml'), _pgpBob, contacts: saved('pgp-subkey-late.pub.asc'))?.status,
          'expired');
    });

    test('a signing subkey claimed by another key without its back-signature: invalid', () {
      // Bob's primary key binds Alice's signing subkey for signing; only
      // Alice's subkey could add the back-signature, so the binding lacks it.
      final alice = OpenPGP.readPublicKey(_text('pgp-subkey.pub.asc'));
      final bob = unlockOpenPgpKey(_pgpBob.data, _pgpBob.secret);
      final subkey = alice.subkeys.first.keyPacket;
      final binding = SignaturePacket.createSubkeyBinding(bob.secretKeyPacket, subkey, forSigning: true);
      final forged = PacketList([...bob.publicKey.packetList, subkey, binding]);
      final contact = [
        ContactKey(
            id: 'forged',
            kind: MailKeyKind.openpgp,
            emails: const ['alice@example.test'],
            label: 'forged',
            data: OpenPGP.readPublicKey(
                    '-----BEGIN PGP PUBLIC KEY BLOCK-----\n\n${base64Encode(forged.encode())}\n'
                    '-----END PGP PUBLIC KEY BLOCK-----\n')
                .armor()),
      ];
      expect(_check(_fixture('pgp-subkey.eml'), _pgpBob, contacts: contact)?.status, 'invalid');
    });
  });
}
