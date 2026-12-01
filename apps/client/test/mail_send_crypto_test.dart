import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:daily_postbox/services/mail_crypto/ber.dart';
import 'package:daily_postbox/services/mail_crypto/contact_keys.dart';
import 'package:daily_postbox/services/mail_crypto/mail_composer.dart';
import 'package:daily_postbox/services/mail_crypto/mail_crypto_error.dart';
import 'package:daily_postbox/services/mail_crypto/mail_decryptor.dart';
import 'package:daily_postbox/services/mail_crypto/mail_keys.dart';
import 'package:daily_postbox/services/mail_crypto/smime.dart';
import 'package:dart_pg/dart_pg.dart';
import 'package:enough_mail/mime.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart';

// Every key under test/fixtures/mail_crypto is a TEST-ONLY fixture with the
// password "test-only-pass"; none belongs to a real person or account.
const _password = 'test-only-pass';
const _body = '테스트 전용 서명·암호화 메일입니다.\n두 번째 줄.';

Uint8List _fixture(String name) =>
    File('test/fixtures/mail_crypto/test-only-$name').readAsBytesSync();
String _text(String name) => String.fromCharCodes(_fixture(name));

final _alice = smimeKeyFromPkcs12(_fixture('alice-aes.p12'), _password);
final _bob = smimeKeyFromPkcs12(_fixture('bob.p12'), _password);
final _bobCert = contactKeysFromFile(_fixture('bob.pem'));
final _pgpAlice = openPgpKeyFromArmored(_text('pgp-ecc.key.asc'), _password);
final _pgpBob = openPgpKeyFromArmored(_text('pgp-bob.key.asc'), _password);
final _pgpBobPublic = contactKeysFromFile(Uint8List.fromList(
    utf8.encode(unlockOpenPgpKey(_pgpBob.data, _pgpBob.secret).publicKey.armor())));

String _certKey(MailKey key) => readPkcs12(base64Decode(key.data), key.secret).certificate!.sha256;
String _pgpKey(MailKey key) => unlockOpenPgpKey(key.data, key.secret)
    .publicKey
    .fingerprint
    .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
    .join();

/// [raw] with an extra top-level header, as a relay (or attacker) could add
/// outside the signed part.
Uint8List _withHeader(Uint8List raw, String header) =>
    Uint8List.fromList(latin1.encode('$header\r\n${latin1.decode(raw)}'));

Uint8List _build(MailKey own, {bool sign = false, bool encrypt = false,
    List<ContactKey> contacts = const [], List<SecureMailFile> files = const [], List<String>? bcc,
    List<String>? to}) =>
    buildSecureMail(SecureMailRequest(
      from: 'alice@example.test',
      to: to ?? ['bob@example.test'],
      bcc: bcc ?? const [],
      subject: '보안 메일 테스트',
      body: _body,
      ownKey: own,
      sign: sign,
      encrypt: encrypt,
      contactKeys: contacts,
      attachments: files,
      inReplyTo: '<parent@example.test>',
      references: const ['<root@example.test>'],
    ));

String _headers(Uint8List raw) {
  final text = latin1.decode(raw);
  return text.substring(0, text.indexOf('\r\n\r\n'));
}

/// The signed part and signature of a multipart/signed message, as RFC 1847 splits them.
(Uint8List, MimePart) _splitSigned(Uint8List raw) {
  final message = MimeMessage.parseFromData(raw);
  final boundary = message.getHeaderContentType()!.parameters['boundary']!;
  final text = latin1.decode(raw);
  final start = text.indexOf('--$boundary\r\n') + boundary.length + 4;
  final end = text.indexOf('\r\n--$boundary', start);
  return (Uint8List.fromList(latin1.encode(text.substring(start, end))), message.parts![1]);
}

void main() {
  test('every line ends with CRLF, Bcc stays out of the headers', () {
    final raw = latin1.decode(_build(_alice, sign: true, bcc: ['carol@example.test']));
    expect(raw.replaceAll('\r\n', '').contains('\n'), isFalse);
    expect(raw.toLowerCase(), isNot(contains('carol@example.test')));
    expect(raw.split('\r\n').every((line) => line.length <= 998), isTrue);
    final headers = _headers(Uint8List.fromList(latin1.encode(raw)));
    expect(headers, contains('Subject: =?UTF-8?B?'));
    expect(headers, contains('In-Reply-To: <parent@example.test>'));
    expect(headers, contains('References: <root@example.test>\r\n <parent@example.test>'));
  });

  test('40 recipients fold onto lines under the SMTP limit', () {
    final many = [for (var i = 0; i < 40; i++) 'recipient-${i.toString().padLeft(2, '0')}@example.test'];
    final raw = _build(_alice, sign: true, to: many, files: [
      (filename: '${'아주 긴 파일 이름' * 30}.pdf', contentType: 'application/pdf', bytes: Uint8List(3)),
    ]);
    final lines = latin1.decode(raw).split('\r\n');
    expect(lines.every((line) => line.length <= 998), isTrue);
    expect(lines.where((line) => line.startsWith('To:') || line.startsWith(' recipient-')).every((l) => l.length <= 78),
        isTrue);
    final message = MimeMessage.parseFromData(raw);
    expect(message.to!.map((address) => address.email), many);
  });

  group('S/MIME', () {
    test('signs with a detached CMS signature that matches the signed part', () {
      final raw = _build(_alice, sign: true);
      final headers = _headers(raw);
      expect(headers, contains('multipart/signed; protocol="application/pkcs7-signature"; micalg=sha-256'));
      final (signed, signature) = _splitSigned(raw);
      expect(signature.mediaType.text, 'application/pkcs7-signature');
      final cms = Ber.parse(signature.decodeContentBinary()!);
      final signedData = cms[1][0];
      // Detached: encapContentInfo carries no content.
      expect(signedData[2].children.length, 1);
      final signerInfo = signedData.children.last[0];
      final attributes = Uint8List.fromList(signerInfo[3].encoded)..[0] = 0x31;
      final digest = signerInfo[3].children
          .firstWhere((item) => item[0].oid == '1.2.840.113549.1.9.4')[1][0]
          .octets;
      expect(digest, SHA256Digest().process(signed));
      final certificate = signedDataCertificates(signature.decodeContentBinary()!).single;
      expect(certificate.emails, ['alice@example.test']);
      final verifier = RSASigner(SHA256Digest(), '0609608648016503040201')
        ..init(false, PublicKeyParameter<RSAPublicKey>(
            RSAPublicKey(certificate.modulus!, certificate.exponent!)));
      expect(verifier.verifySignature(attributes, RSASignature(signerInfo[5].octets)), isTrue);
      // The signed part is the readable body.
      expect(MimeMessage.parseFromData(signed).decodeTextPlainPart(), _body.replaceAll('\n', '\r\n'));
    });

    test('encrypts to every recipient and to the sender', () {
      final raw = _build(_alice, encrypt: true, contacts: _bobCert);
      expect(_headers(raw), contains('application/pkcs7-mime; smime-type=enveloped-data'));
      expect(latin1.decode(raw), isNot(contains(base64Encode(utf8.encode('테스트')))));
      expect(decryptMailSource(raw, [_alice]).text, _body.replaceAll('\n', '\r\n'));
      expect(decryptMailSource(raw, [_bob]).text, _body.replaceAll('\n', '\r\n'));
    });

    test('signs and encrypts together, with files inside the encryption', () {
      final raw = _build(_alice, sign: true, encrypt: true, contacts: _bobCert, files: [
        (filename: '보고서.pdf', contentType: 'application/pdf', bytes: Uint8List.fromList([1, 2, 3])),
      ]);
      expect(decryptMailSource(raw, [_bob]).text, _body.replaceAll('\n', '\r\n'));
      final message = MimeMessage.parseFromData(raw);
      final identity = readPkcs12(base64Decode(_bob.data), _bob.secret);
      final inner = MimeMessage.parseFromData(decryptCms(message.decodeContentBinary()!, [identity]));
      expect(inner.mediaType.text, 'multipart/signed');
      final file = inner.allPartsFlat.firstWhere((part) => part.decodeFileName() == '보고서.pdf');
      expect(file.decodeContentBinary(), [1, 2, 3]);
    });

    test('names the recipients without a certificate', () {
      expect(
        () => _build(_alice, encrypt: true, bcc: ['carol@example.test']),
        throwsA(isA<MissingRecipientKeys>().having(
            (error) => error.addresses, 'addresses', ['bob@example.test', 'carol@example.test'])),
      );
    });

    test('a CA-issued certificate with subjectAltName signs too', () {
      final aliceCa = smimeKeyFromPkcs12(_fixture('alice-ca.p12'), _password);
      expect(aliceCa.emails, ['alice@example.test']);
      final keys = contactKeysFromSignedMail(_build(aliceCa, sign: true), 'alice@example.test',
          keySource: 'certificate', signerKey: _certKey(aliceCa));
      expect(keys.single.emails, ['alice@example.test']);
    });

    test('intermediate CAs from the PKCS#12 file travel with the signature', () {
      final chained = smimeKeyFromPkcs12(_fixture('alice-chain.p12'), _password);
      final (_, signature) = _splitSigned(_build(chained, sign: true));
      final certificates = signedDataCertificates(signature.decodeContentBinary()!);
      expect(certificates.first.emails, ['alice@example.test']);
      expect(certificates.map((item) => item.name), contains('Test Only Intermediate CA'));
    });

    test('only the certificate the verified signature names is saved', () {
      final raw = _build(_alice, sign: true);
      final keys = contactKeysFromSignedMail(raw, 'Alice <alice@example.test>',
          keySource: 'certificate', signerKey: _certKey(_alice));
      expect(keys.single.kind, MailKeyKind.smime);
      expect(keys.single.emails, ['alice@example.test']);
      expect(
          contactKeysFromSignedMail(raw, 'mallory@example.test',
              keySource: 'certificate', signerKey: _certKey(_alice)),
          isEmpty);
      // Another certificate's identity matches nothing in this mail.
      expect(
          contactKeysFromSignedMail(raw, 'alice@example.test',
              keySource: 'certificate', signerKey: _certKey(_bob)),
          isEmpty);
    });

    test('an Autocrypt header added outside the S/MIME signature is not saved', () {
      final bobPublic = unlockOpenPgpKey(_pgpBob.data, _pgpBob.secret).publicKey;
      final forged = _withHeader(_build(_alice, sign: true),
          'Autocrypt: addr=alice@example.test; keydata=${base64Encode(bobPublic.packetList.encode())}');
      final keys = contactKeysFromSignedMail(forged, 'alice@example.test',
          keySource: 'certificate', signerKey: _certKey(_alice));
      expect(keys.single.kind, MailKeyKind.smime);
    });
  });

  group('OpenPGP', () {
    test('signs as PGP/MIME with the key in an Autocrypt header', () {
      final raw = _build(_pgpAlice, sign: true);
      final headers = _headers(raw);
      // micalg names the hash the key prefers (RFC 3156 5).
      expect(headers, matches(RegExp(r'multipart/signed; micalg=pgp-sha(256|384|512); protocol="application/pgp-signature"')));
      expect(headers, contains('Autocrypt: addr=alice@example.test; keydata=\r\n '));
      final (signed, signature) = _splitSigned(raw);
      final public = unlockOpenPgpKey(_pgpAlice.data, _pgpAlice.secret).publicKey;
      final verified = OpenPGP.readSignature(signature.decodeContentText()!.replaceAll('\r\n', '\n'))
          .verify([public], OpenPGP.createLiteralMessage(signed).literalData);
      expect(verified.single.isVerified, isTrue);
      final saved = contactKeysFromSignedMail(raw, 'alice@example.test',
          keySource: 'autocrypt', signerKey: _pgpKey(_pgpAlice));
      expect(saved.single.kind, MailKeyKind.openpgp);
      // Not the key the server checked the signature with: nothing is saved.
      expect(
          contactKeysFromSignedMail(raw, 'alice@example.test',
              keySource: 'autocrypt', signerKey: _pgpKey(_pgpBob)),
          isEmpty);
    });

    test('encrypts (and signs) to the recipients and the sender', () {
      for (final sign in [false, true]) {
        final raw = _build(_pgpAlice, sign: sign, encrypt: true, contacts: _pgpBobPublic);
        expect(_headers(raw), contains('multipart/encrypted; protocol="application/pgp-encrypted"'));
        expect(decryptMailSource(raw, [_pgpAlice]).text, _body.replaceAll('\n', '\r\n'));
        expect(decryptMailSource(raw, [_pgpBob]).text, _body.replaceAll('\n', '\r\n'));
      }
    });

    test('an S/MIME certificate does not count as an OpenPGP key', () {
      expect(() => _build(_pgpAlice, encrypt: true, contacts: _bobCert),
          throwsA(isA<MissingRecipientKeys>()));
    });
  });

  group('contact keys', () {
    test('a PEM certificate and an armored public key are read', () {
      expect(_bobCert.single.emails, ['bob@example.test']);
      expect(_pgpBobPublic.single.emails, ['bob@example.test']);
      expect(contactKeysFromFile(base64Decode(_bobCert.single.data)).single.label, 'bob@example.test');
    });

    test('a private key or garbage is refused', () {
      MailCryptoError? errorOf(Uint8List bytes) {
        try {
          contactKeysFromFile(bytes);
        } on MailCryptoException catch (error) {
          return error.error;
        }
        return null;
      }

      expect(errorOf(_fixture('pgp-bob.key.asc')), MailCryptoError.notPublicKey);
      expect(errorOf(Uint8List.fromList([1, 2, 3])), MailCryptoError.damaged);
    });

    test('round-trip through JSON', () {
      final copy = ContactKey.fromJson(_bobCert.single.toJson())!;
      expect(copy.emails, ['bob@example.test']);
      expect(copy.data, _bobCert.single.data);
    });
  });

  // Fixtures for the server's signature checks (apps/server/test), written
  // only when asked: WRITE_SERVER_FIXTURES=1 flutter test test/mail_send_crypto_test.dart
  test('server fixtures', () {
    // Signed with a certificate from a test-only CA, so the server's chain
    // check can say "verified" with that CA as the trusted root.
    final aliceCa = smimeKeyFromPkcs12(_fixture('alice-ca.p12'), _password);
    final out = Directory('../server/test/fixtures/device-signed');
    out.createSync(recursive: true);
    File('${out.path}/smime-signed.eml').writeAsBytesSync(_build(aliceCa, sign: true));
    File('${out.path}/pgp-signed.eml').writeAsBytesSync(_build(_pgpAlice, sign: true));
    File('${out.path}/smime-signed-encrypted.eml')
        .writeAsBytesSync(_build(aliceCa, sign: true, encrypt: true, contacts: _bobCert));
    File('${out.path}/mail-ca.pem').writeAsBytesSync(_fixture('mail-ca.pem'));
    // Signed through an intermediate CA; only the root is trusted on the server.
    final chained = smimeKeyFromPkcs12(_fixture('alice-chain.p12'), _password);
    File('${out.path}/smime-signed-chain.eml').writeAsBytesSync(_build(chained, sign: true));
    File('${out.path}/chain-root.pem').writeAsBytesSync(_fixture('chain-root.pem'));
    // The keys the app would save, which the server must name as signerKey.
    File('${out.path}/signer-keys.json').writeAsStringSync(
        jsonEncode({'smime': _certKey(aliceCa), 'smimeChain': _certKey(chained), 'openpgp': _pgpKey(_pgpAlice)}));
  }, skip: Platform.environment['WRITE_SERVER_FIXTURES'] != '1');
}
