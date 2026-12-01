import 'dart:convert';
import 'dart:math' show Random;
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import 'ber.dart';
import 'mail_crypto_error.dart';

// Minimal PKCS#12 reader and CMS (RFC 5652/5083) decryptor: RSA key
// transport (PKCS#1 v1.5, OAEP) with AES-CBC/GCM or 3DES content. No
// maintained Dart package covers CMS decryption, so it is built on
// pointycastle primitives.

const _oidData = '1.2.840.113549.1.7.1';
const _oidSignedData = '1.2.840.113549.1.7.2';
const _oidEnvelopedData = '1.2.840.113549.1.7.3';
const _oidEncryptedData = '1.2.840.113549.1.7.6';
const _oidAuthEnvelopedData = '1.2.840.113549.1.9.16.1.23';
const _oidKeyBag = '1.2.840.113549.1.12.10.1.1';
const _oidShroudedKeyBag = '1.2.840.113549.1.12.10.1.2';
const _oidCertBag = '1.2.840.113549.1.12.10.1.3';
const _oidX509Cert = '1.2.840.113549.1.9.22.1';
const _oidRsa = '1.2.840.113549.1.1.1';
const _oidOaep = '1.2.840.113549.1.1.7';
const _oidEmail = '1.2.840.113549.1.9.1';
const _oidCommonName = '2.5.4.3';
const _gcmOids = {
  '2.16.840.1.101.3.4.1.6',
  '2.16.840.1.101.3.4.1.26',
  '2.16.840.1.101.3.4.1.46',
};

/// A private key from a PKCS#12 file and the certificate that goes with it.
class SmimeIdentity {
  const SmimeIdentity({
    required this.privateKey,
    required this.label,
    this.certificate,
    this.chain = const [],
  });

  final RSAPrivateKey privateKey;

  /// Email address or name from the certificate, for the key list.
  final String label;

  /// The key's own certificate; without one the key can decrypt but not sign.
  final SmimeCertificate? certificate;

  /// The other certificates in the PKCS#12 file (issuing CAs).
  final List<SmimeCertificate> chain;
  BigInt? get serial => certificate?.serial;
  Uint8List? get issuer => certificate?.issuer;
  List<String> get emails => certificate?.emails ?? const [];
}

/// Reads the first RSA private key of a PKCS#12 (.p12/.pfx) file.
SmimeIdentity readPkcs12(Uint8List bytes, String password) {
  try {
    return _readPkcs12(bytes, password);
  } on MailCryptoException {
    rethrow;
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
}

SmimeIdentity _readPkcs12(Uint8List bytes, String password) {
  final pfx = Ber.parse(bytes);
  final authSafe = pfx[1];
  // Public-key integrity mode (signed authSafe) is not used by mail clients.
  if (authSafe[0].oid != _oidData) throw const MailCryptoException(MailCryptoError.unsupported);
  final authData = authSafe[1][0].octets;
  if (pfx.children.length > 2) _checkMac(pfx[2], authData, password);

  final keys = <RSAPrivateKey>[];
  final certs = <SmimeCertificate>[];
  for (final info in Ber.parse(authData).children) {
    final type = info[0].oid;
    final Uint8List contents;
    if (type == _oidData) {
      contents = info[1][0].octets;
    } else if (type == _oidEncryptedData) {
      final encrypted = info[1][0][1];
      contents = _pbeDecrypt(encrypted[1], encrypted[2].octets, password);
    } else {
      continue;
    }
    for (final bag in Ber.parse(contents).children) {
      final value = bag[1][0];
      switch (bag[0].oid) {
        case _oidKeyBag:
          keys.add(_rsaKey(value));
        case _oidShroudedKeyBag:
          keys.add(_rsaKey(Ber.parse(_pbeDecrypt(value[0], value[1].octets, password))));
        case _oidCertBag when value[0].oid == _oidX509Cert:
          certs.add(SmimeCertificate.parse(value[1][0].octets));
      }
    }
  }
  // shortcut: one identity per file, the usual export; import a second file for another key.
  if (keys.isEmpty) throw const MailCryptoException(MailCryptoError.noPrivateKey);
  final key = keys.first;
  final cert = certs.where((item) => item.modulus == key.modulus).firstOrNull;
  return SmimeIdentity(
    privateKey: key,
    label: cert?.label ?? 'S/MIME',
    certificate: cert,
    // Intermediate (and root) CAs exported with the key, sent with signatures
    // so recipients can build the chain to their trusted root.
    chain: [for (final item in certs) if (!identical(item, cert)) item],
  );
}

void _checkMac(Ber macData, Uint8List data, String password) {
  final digestOid = macData[0][0][0].oid;
  final expected = macData[0][1].octets;
  final salt = macData[1].octets;
  final iterations = macData.children.length > 2 ? _iterations(macData[2]) : 1;
  final digest = _digest(digestOid);
  final generator = PKCS12ParametersGenerator(digest)..init(_bmpPassword(password), salt, iterations);
  final key = generator.generateDerivedMacParameters(digest.digestSize);
  final mac = HMac.withDigest(_digest(digestOid))..init(key);
  if (!bytesEqual(mac.process(data), expected)) {
    throw const MailCryptoException(MailCryptoError.wrongPassword);
  }
}

int _iterations(Ber value) {
  final count = value.integer;
  // A huge count from a crafted file would hang the import.
  if (count > BigInt.from(10000000)) throw const MailCryptoException(MailCryptoError.unsupported);
  return count.toInt();
}

Digest _digest(String oid) => switch (oid) {
      '1.3.14.3.2.26' => SHA1Digest(),
      '2.16.840.1.101.3.4.2.1' => SHA256Digest(),
      '2.16.840.1.101.3.4.2.2' => SHA384Digest(),
      '2.16.840.1.101.3.4.2.3' => SHA512Digest(),
      _ => throw const MailCryptoException(MailCryptoError.unsupported),
    };

// PKCS#12 passwords are BMPString: UTF-16BE with a closing 00 00.
Uint8List _bmpPassword(String password) {
  final units = password.codeUnits;
  final out = Uint8List(units.length * 2 + 2);
  for (var i = 0; i < units.length; i++) {
    out[i * 2] = units[i] >> 8;
    out[i * 2 + 1] = units[i] & 0xff;
  }
  return out;
}

Uint8List _pbeDecrypt(Ber algorithm, Uint8List data, String password) {
  final params = algorithm.children.length > 1 ? algorithm[1] : null;
  Uint8List pkcs12(BlockCipher engine, int keyLength, {bool rc2 = false}) {
    final generator = PKCS12ParametersGenerator(SHA1Digest())
      ..init(_bmpPassword(password), params![0].octets, _iterations(params[1]));
    final derived = generator.generateDerivedParametersWithIV(keyLength, 8);
    final key = derived.parameters! as KeyParameter;
    return _passwordDecrypt(
      engine,
      rc2 ? RC2Parameters(key.key, bits: keyLength * 8) : key,
      derived.iv,
      data,
    );
  }

  return switch (algorithm[0].oid) {
    '1.2.840.113549.1.12.1.3' => pkcs12(DESedeEngine(), 24),
    '1.2.840.113549.1.12.1.4' => pkcs12(DESedeEngine(), 16),
    '1.2.840.113549.1.12.1.5' => pkcs12(RC2Engine(), 16, rc2: true),
    '1.2.840.113549.1.12.1.6' => pkcs12(RC2Engine(), 5, rc2: true),
    '1.2.840.113549.1.5.13' => _pbes2(params!, data, password),
    _ => throw const MailCryptoException(MailCryptoError.unsupported),
  };
}

Uint8List _pbes2(Ber params, Uint8List data, String password) {
  final kdf = params[0];
  final scheme = params[1];
  if (kdf[0].oid != '1.2.840.113549.1.5.12') throw const MailCryptoException(MailCryptoError.unsupported);
  final pbkdf2 = kdf[1];
  var index = 2;
  int? keyLength;
  if (pbkdf2.children.length > index && pbkdf2[index].tag == 0x02) {
    keyLength = pbkdf2[index++].integer.toInt();
  }
  final prfOid = pbkdf2.children.length > index ? pbkdf2[index][0].oid : '1.2.840.113549.2.7';
  final prf = switch (prfOid) {
    '1.2.840.113549.2.7' => SHA1Digest(),
    '1.2.840.113549.2.9' => SHA256Digest(),
    '1.2.840.113549.2.10' => SHA384Digest(),
    '1.2.840.113549.2.11' => SHA512Digest(),
    _ => throw const MailCryptoException(MailCryptoError.unsupported),
  };
  final (engine, length) = _cbcCipher(scheme[0].oid);
  final derivator = PBKDF2KeyDerivator(HMac.withDigest(prf))
    ..init(Pbkdf2Parameters(pbkdf2[0].octets, _iterations(pbkdf2[1]), keyLength ?? length));
  final key = derivator.process(Uint8List.fromList(utf8.encode(password)));
  return _passwordDecrypt(engine, KeyParameter(key), scheme[1].octets, data);
}

// Without a MAC, a wrong password shows up as bad padding.
Uint8List _passwordDecrypt(BlockCipher engine, CipherParameters key, Uint8List iv, Uint8List data) {
  try {
    return _cbcDecrypt(engine, key, iv, data);
  } on ArgumentError {
    throw const MailCryptoException(MailCryptoError.wrongPassword);
  }
}

(BlockCipher, int) _cbcCipher(String oid) => switch (oid) {
      '2.16.840.1.101.3.4.1.2' => (AESEngine(), 16),
      '2.16.840.1.101.3.4.1.22' => (AESEngine(), 24),
      '2.16.840.1.101.3.4.1.42' => (AESEngine(), 32),
      '1.2.840.113549.3.7' => (DESedeEngine(), 24),
      _ => throw const MailCryptoException(MailCryptoError.unsupported),
    };

Uint8List _cbcDecrypt(BlockCipher engine, CipherParameters key, Uint8List iv, Uint8List data) {
  final cipher = PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(engine))
    ..init(false, PaddedBlockCipherParameters(ParametersWithIV(key, iv), null));
  return cipher.process(data);
}

RSAPrivateKey _rsaKey(Ber privateKeyInfo) {
  if (privateKeyInfo[1][0].oid != _oidRsa) {
    throw const MailCryptoException(MailCryptoError.unsupported);
  }
  final key = Ber.parse(privateKeyInfo[2].octets);
  return RSAPrivateKey(key[1].integer, key[3].integer, key[4].integer, key[5].integer);
}

/// The parts of an X.509 certificate that S/MIME signing and encryption use.
class SmimeCertificate {
  SmimeCertificate._(this.der, this.serial, this.serialEncoded, this.issuer, this.modulus,
      this.exponent, this.emails, this.name, this.notBefore, this.notAfter, this.subjectKeyId, this.allowsEmailSigning);

  /// Throws [FormatException] (or a range error) for anything but a certificate.
  factory SmimeCertificate.parse(Uint8List der) {
    final tbs = Ber.parse(der)[0];
    final at = tbs[0].tag == 0xa0 ? 1 : 0;
    final spki = tbs[at + 5];
    BigInt? modulus;
    BigInt? exponent;
    if (spki[0][0].oid == _oidRsa) {
      final bits = spki[1].value;
      final rsa = Ber.parse(Uint8List.sublistView(bits, 1));
      modulus = rsa[0].integer;
      exponent = rsa[1].integer;
    }
    final emails = <String>[];
    String? name;
    for (final rdn in tbs[at + 4].children) {
      for (final attribute in rdn.children) {
        switch (attribute[0].oid) {
          case _oidEmail:
            emails.add(attribute[1].text);
          case _oidCommonName:
            name ??= attribute[1].text;
        }
      }
    }
    // subjectAltName rfc822Name entries ([3] extensions, then [1] IA5String).
    Uint8List? subjectKeyId;
    var allowsEmailSigning = true;
    for (final field in tbs.children.skip(at + 6)) {
      if (field.tag != 0xa3) continue;
      for (final extension in field[0].children) {
        switch (extension[0].oid) {
          case '2.5.29.17':
            for (final general in Ber.parse(extension.children.last.octets).children) {
              if (general.tag == 0x81) emails.add(general.text);
            }
          case '2.5.29.14':
            subjectKeyId = Uint8List.fromList(Ber.parse(extension.children.last.octets).value);
          // RFC 8550 4.4.2-4.4.4, as the server's allowsEmailSigning:
          // digitalSignature (0x80) or nonRepudiation (0x40) ...
          case '2.5.29.15':
            final bits = Ber.parse(extension.children.last.octets).value;
            if (bits.length < 2 || bits[1] & 0xc0 == 0) allowsEmailSigning = false;
          // ... and emailProtection or anyExtendedKeyUsage.
          case '2.5.29.37':
            final purposes = [for (final item in Ber.parse(extension.children.last.octets).children) item.oid];
            if (!purposes.contains('1.3.6.1.5.5.7.3.4') && !purposes.contains('2.5.29.37.0')) {
              allowsEmailSigning = false;
            }
        }
      }
    }
    return SmimeCertificate._(
      Uint8List.fromList(der),
      tbs[at].integer,
      Uint8List.fromList(tbs[at].encoded),
      Uint8List.fromList(tbs[at + 2].encoded),
      modulus,
      exponent,
      {for (final email in emails) email.trim().toLowerCase()}.toList(),
      name,
      _asn1Time(tbs[at + 3][0]),
      _asn1Time(tbs[at + 3][1]),
      subjectKeyId,
      allowsEmailSigning,
    );
  }

  final Uint8List der;
  final BigInt serial;

  /// The serial INTEGER as encoded, copied as is into recipient and signer IDs.
  final Uint8List serialEncoded;
  final Uint8List issuer;
  final BigInt? modulus;
  final BigInt? exponent;

  /// Lower-cased addresses from the subject and subjectAltName.
  final List<String> emails;
  final String? name;

  String? get label => emails.firstOrNull ?? name;

  /// Start and end of the validity period.
  final DateTime notBefore;
  final DateTime notAfter;

  /// The subjectKeyIdentifier extension, which a signer may be named by.
  final Uint8List? subjectKeyId;

  /// Key Usage and Extended Key Usage, when present, allow signing mail.
  final bool allowsEmailSigning;

  /// Lower-case hex SHA-256 of the certificate, as the server names a
  /// verified signer (SignatureCheck.signerKey).
  String get sha256 =>
      SHA256Digest().process(der).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  Uint8List get _issuerAndSerial => derSequence([issuer, serialEncoded]);
}

/// Decrypts CMS EnvelopedData/AuthEnvelopedData (the body of an S/MIME
/// application/pkcs7-mime part) and returns the inner MIME entity.
Uint8List decryptCms(Uint8List data, List<SmimeIdentity> identities) {
  if (identities.isEmpty) throw const MailCryptoException(MailCryptoError.noKeys);
  try {
    return _decryptCms(data, identities);
  } on MailCryptoException {
    rethrow;
  } catch (_) {
    throw const MailCryptoException(MailCryptoError.damaged);
  }
}

Uint8List _decryptCms(Uint8List data, List<SmimeIdentity> identities) {
  final info = Ber.parse(data);
  final type = info[0].oid;
  final authenticated = type == _oidAuthEnvelopedData;
  if (!authenticated && type != _oidEnvelopedData) {
    throw const MailCryptoException(MailCryptoError.unsupported);
  }
  final body = info[1][0];
  var index = 1;
  if (body[index].tag == 0xa0) index++; // originatorInfo
  final recipients = body[index++].children;
  final content = body[index++];
  Uint8List? mac;
  Uint8List? aad;
  if (authenticated) {
    if (body[index].tag == 0xa1) {
      // authAttrs are authenticated as a DER SET, not with their [1] tag.
      aad = Uint8List.fromList(body[index++].encoded)..[0] = 0x31;
    }
    mac = body[index].octets;
  }
  // Detached content (no encryptedContent) is not used for mail.
  if (content.children.length < 3) throw const MailCryptoException(MailCryptoError.unsupported);
  final algorithm = content[1];
  final encrypted = content[2].octets;

  // Only key transport (RSA). Key agreement (ECDH) and others are tagged [1]+.
  final keyTransports = recipients.where((item) => item.tag == 0x30).toList();
  if (keyTransports.isEmpty) throw const MailCryptoException(MailCryptoError.unsupported);
  bool names(Ber recipient, SmimeIdentity identity) {
    final rid = recipient[1];
    return rid.tag == 0x30 &&
        identity.serial != null &&
        rid[1].integer == identity.serial &&
        bytesEqual(rid[0].encoded, identity.issuer!);
  }

  // Recipients naming one of our certificates first, then every other pair
  // (recipients named by subject key identifier, keys without a certificate).
  final pairs = [
    for (final recipient in keyTransports)
      for (final identity in identities)
        if (names(recipient, identity)) (recipient, identity, true),
    for (final recipient in keyTransports)
      for (final identity in identities)
        if (!names(recipient, identity)) (recipient, identity, false),
  ];
  var failure = MailCryptoError.noMatchingKey;
  for (final (recipient, identity, named) in pairs) {
    final Uint8List contentKey;
    try {
      contentKey = _unwrapKey(recipient[2], recipient[3].octets, identity.privateKey);
    } on MailCryptoException catch (error) {
      if (named) failure = error.error;
      continue;
    } catch (_) {
      // Not this key; for a recipient naming our certificate, a broken one.
      if (named) failure = MailCryptoError.damaged;
      continue;
    }
    try {
      return _decryptContent(algorithm, contentKey, encrypted, mac, aad);
    } on MailCryptoException catch (error) {
      if (named || error.error == MailCryptoError.unsupported) failure = error.error;
    } catch (_) {
      if (named) failure = MailCryptoError.damaged;
    }
  }
  throw MailCryptoException(failure);
}

Uint8List _unwrapKey(Ber algorithm, Uint8List encryptedKey, RSAPrivateKey key) {
  final AsymmetricBlockCipher cipher;
  switch (algorithm[0].oid) {
    case _oidRsa:
      cipher = PKCS1Encoding(RSAEngine());
    case _oidOaep:
      final digestOid = _oaepDigestOid(algorithm);
      cipher = OAEPEncoding.withCustomDigest(() => _digest(digestOid), RSAEngine());
    default:
      throw const MailCryptoException(MailCryptoError.unsupported);
  }
  cipher.init(false, PrivateKeyParameter<RSAPrivateKey>(key));
  return cipher.process(encryptedKey);
}

// RSAES-OAEP-params: [0] hash, [1] MGF1 with its hash, [2] label. pointycastle
// uses one hash for both, the usual pairing; a custom label is not supported.
String _oaepDigestOid(Ber algorithm) {
  var hash = '1.3.14.3.2.26';
  var mgfHash = hash;
  if (algorithm.children.length > 1 && algorithm[1].tag == 0x30) {
    for (final field in algorithm[1].children) {
      switch (field.tag) {
        case 0xa0:
          hash = field[0][0].oid;
        case 0xa1:
          mgfHash = field[0][1][0].oid;
        case 0xa2:
          throw const MailCryptoException(MailCryptoError.unsupported);
      }
    }
  }
  if (hash != mgfHash) throw const MailCryptoException(MailCryptoError.unsupported);
  return hash;
}

Uint8List _decryptContent(Ber algorithm, Uint8List key, Uint8List data, Uint8List? mac, Uint8List? aad) {
  final oid = algorithm[0].oid;
  if (_gcmOids.contains(oid)) {
    final params = algorithm[1];
    // GCMParameters { nonce, icvLen DEFAULT 12 }; some senders give the nonce
    // alone and append a 16-byte tag to the ciphertext.
    final sequence = params.tag == 0x30;
    final nonce = sequence ? params[0].octets : params.octets;
    final tagLength = sequence ? (params.children.length > 1 ? params[1].integer.toInt() : 12) : 16;
    final input = mac == null ? data : Uint8List.fromList([...data, ...mac]);
    final cipher = GCMBlockCipher(AESEngine())
      ..init(false, AEADParameters(KeyParameter(key), tagLength * 8, nonce, aad ?? Uint8List(0)));
    return cipher.process(input);
  }
  final (engine, length) = _cbcCipher(oid);
  if (key.length != length) throw ArgumentError('content key length');
  return _cbcDecrypt(engine, KeyParameter(key), algorithm[1].octets, data);
}

/// The content of an opaque S/MIME signed-data blob, or null for anything
/// else. The signature is not checked here (decrypted mail only).
Uint8List? signedDataContent(Uint8List data) {
  try {
    final info = Ber.parse(data);
    if (info[0].oid != _oidSignedData) return null;
    final encapsulated = info[1][0][2];
    return encapsulated.children.length > 1 ? encapsulated[1][0].octets : null;
  } catch (_) {
    return null;
  }
}

const _oidSha256 = '2.16.840.1.101.3.4.2.1';
const _oidAes256Cbc = '2.16.840.1.101.3.4.1.42';

SecureRandom _secureRandom() {
  final seed = Random.secure();
  return FortunaRandom()
    ..seed(KeyParameter(Uint8List.fromList([for (var i = 0; i < 32; i++) seed.nextInt(256)])));
}

Uint8List _algorithm(String oid) => derSequence([derOid(oid), derNull]);

String _utcTime(DateTime time) {
  final t = time.toUtc();
  String two(int value) => (value % 100).toString().padLeft(2, '0');
  return '${two(t.year)}${two(t.month)}${two(t.day)}${two(t.hour)}${two(t.minute)}${two(t.second)}Z';
}

/// A detached CMS SignedData (RFC 5652, the application/pkcs7-signature
/// part of RFC 8551 multipart/signed) over [content]: SHA-256 with RSA
/// PKCS#1 v1.5, signed attributes, and the signer's certificate.
Uint8List signCmsDetached(Uint8List content, SmimeIdentity identity, {DateTime? time}) {
  final certificate = identity.certificate;
  if (certificate == null) throw const MailCryptoException(MailCryptoError.unsupported);
  final digest = SHA256Digest().process(content);
  final attributes = derSet([
    derSequence([derOid('1.2.840.113549.1.9.3'), derSet([derOid(_oidData)])]),
    derSequence([
      derOid('1.2.840.113549.1.9.5'),
      derSet([der(0x17, ascii.encode(_utcTime(time ?? DateTime.now())))]),
    ]),
    derSequence([derOid('1.2.840.113549.1.9.4'), derSet([derOctets(digest)])]),
  ]);
  final signer = RSASigner(SHA256Digest(), '0609608648016503040201')
    ..init(true, PrivateKeyParameter<RSAPrivateKey>(identity.privateKey));
  final signature = signer.generateSignature(attributes).bytes;
  final signerInfo = derSequence([
    derInteger(BigInt.one),
    certificate._issuerAndSerial,
    _algorithm(_oidSha256),
    // Signed over as a SET (above); carried with the implicit [0] tag.
    Uint8List.fromList(attributes)..[0] = 0xa0,
    _algorithm(_oidRsa),
    derOctets(signature),
  ]);
  final signedData = derSequence([
    derInteger(BigInt.one),
    derSet([_algorithm(_oidSha256)]),
    derSequence([derOid(_oidData)]),
    der(0xa0, [...certificate.der, for (final ca in identity.chain) ...ca.der]),
    derSet([signerInfo]),
  ]);
  return derSequence([derOid(_oidSignedData), der(0xa0, signedData)]);
}

/// CMS EnvelopedData (the application/pkcs7-mime enveloped-data body) of
/// [content] for [recipients]: AES-256-CBC content, RSA PKCS#1 v1.5 key
/// transport to each certificate.
Uint8List envelopeCms(Uint8List content, List<SmimeCertificate> recipients) {
  final random = _secureRandom();
  final key = random.nextBytes(32);
  final iv = random.nextBytes(16);
  final cipher = PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))
    ..init(true, PaddedBlockCipherParameters(ParametersWithIV(KeyParameter(key), iv), null));
  final encrypted = cipher.process(content);
  final infos = <Uint8List>[];
  for (final recipient in recipients) {
    final modulus = recipient.modulus;
    final exponent = recipient.exponent;
    if (modulus == null || exponent == null) throw const MailCryptoException(MailCryptoError.unsupported);
    final wrap = PKCS1Encoding(RSAEngine())
      ..init(true, ParametersWithRandom(PublicKeyParameter<RSAPublicKey>(RSAPublicKey(modulus, exponent)), random));
    infos.add(derSequence([
      derInteger(BigInt.zero),
      recipient._issuerAndSerial,
      _algorithm(_oidRsa),
      derOctets(wrap.process(key)),
    ]));
  }
  final enveloped = derSequence([
    derInteger(BigInt.zero),
    derSet(infos),
    derSequence([
      derOid(_oidData),
      derSequence([derOid(_oidAes256Cbc), derOctets(iv)]),
      der(0x80, encrypted),
    ]),
  ]);
  return derSequence([derOid(_oidEnvelopedData), der(0xa0, enveloped)]);
}

/// Certificates carried in a CMS SignedData (a .p7s signature or opaque
/// signed-data); empty for anything else.
List<SmimeCertificate> signedDataCertificates(Uint8List data) {
  try {
    final info = Ber.parse(data);
    if (info[0].oid != _oidSignedData) return const [];
    final signedData = info[1][0];
    final certificates = signedData.children.where((item) => item.tag == 0xa0).firstOrNull;
    return [
      for (final item in certificates?.children ?? const <Ber>[])
        if (item.tag == 0x30) SmimeCertificate.parse(Uint8List.fromList(item.encoded)),
    ];
  } catch (_) {
    return const [];
  }
}

// UTCTime (YYMMDDHHMMSSZ, years 1950-2049) or GeneralizedTime (YYYYMMDDHHMMSSZ).
DateTime _asn1Time(Ber value) {
  final text = ascii.decode(value.value);
  final full = value.tag == 0x17 ? '${int.parse(text.substring(0, 2)) < 50 ? '20' : '19'}$text' : text;
  return DateTime.parse('${full.substring(0, 8)}T${full.substring(8, 14)}Z');
}

/// An S/MIME signature checked on this device. [valid] is null when the
/// signing certificate is in neither the message nor the saved keys.
typedef SmimeSignature = ({bool? valid, SmimeCertificate? signer, DateTime? signingTime});

/// Checks the first signer of a CMS SignedData [data] (RFC 5652 5.4-5.6):
/// over [detached] content (multipart/signed) or over its own encapsulated
/// content (opaque signed-data). The signing certificate comes from the
/// message or from [known]. RSA PKCS#1 v1.5 or PSS with SHA-1/256/384/512.
/// Throws for a structure it cannot read.
SmimeSignature verifySignedData(
  Uint8List data, {
  Uint8List? detached,
  List<SmimeCertificate> known = const [],
}) {
  final info = Ber.parse(data);
  if (info[0].oid != _oidSignedData) throw const FormatException('Not SignedData');
  final signedData = info[1][0];
  final encapsulated = signedData[2];
  final embedded = encapsulated.children.length > 1 ? encapsulated[1][0].octets : null;
  // With both, a reader shows one content while the signature covers the other.
  if (detached != null && embedded != null) throw const FormatException('Content twice');
  final content = detached ?? embedded ?? (throw const FormatException('No content'));
  final carried = signedData.children.where((item) => item.tag == 0xa0).firstOrNull;
  final certificates = [
    for (final item in carried?.children ?? const <Ber>[])
      if (item.tag == 0x30)
        if (_parseOrNull(item.encoded) case final certificate?) certificate,
    ...known,
  ];
  final signerInfo = signedData.children.last[0];
  final sid = signerInfo[1];
  final signer = certificates.where((certificate) => sid.tag == 0x30
      ? sid[1].integer == certificate.serial && bytesEqual(sid[0].encoded, certificate.issuer)
      : sid.tag == 0x80 &&
          certificate.subjectKeyId != null &&
          bytesEqual(sid.value, certificate.subjectKeyId!)).firstOrNull;
  final digestOid = signerInfo[2][0].oid;
  var index = 3;
  final attributes = signerInfo[index].tag == 0xa0 ? signerInfo[index++] : null;
  final algorithm = signerInfo[index++];
  final signature = signerInfo[index].octets;
  DateTime? signingTime;
  var signed = content;
  if (attributes != null) {
    Uint8List? messageDigest;
    for (final attribute in attributes.children) {
      switch (attribute[0].oid) {
        case '1.2.840.113549.1.9.4':
          messageDigest = attribute[1][0].octets;
        case '1.2.840.113549.1.9.5':
          signingTime = _asn1Time(attribute[1][0]);
      }
    }
    if (messageDigest == null || !bytesEqual(_digest(digestOid).process(content), messageDigest)) {
      return (valid: false, signer: signer, signingTime: signingTime);
    }
    // Signed as a DER SET, carried with the implicit [0] tag.
    signed = Uint8List.fromList(attributes.encoded)..[0] = 0x31;
  }
  if (signer == null) return (valid: null, signer: null, signingTime: signingTime);
  return (
    valid: _rsaVerify(algorithm, digestOid, signer, signed, signature),
    signer: signer,
    signingTime: signingTime,
  );
}

SmimeCertificate? _parseOrNull(Uint8List der) {
  try {
    return SmimeCertificate.parse(der);
  } catch (_) {
    return null;
  }
}

const _oidPss = '1.2.840.113549.1.1.10';
const _pkcs1SignatureOids = {
  _oidRsa,
  '1.2.840.113549.1.1.5', // sha1WithRSAEncryption
  '1.2.840.113549.1.1.11', // sha256WithRSAEncryption
  '1.2.840.113549.1.1.12', // sha384WithRSAEncryption
  '1.2.840.113549.1.1.13', // sha512WithRSAEncryption
};

bool _rsaVerify(Ber algorithm, String digestOid, SmimeCertificate certificate, Uint8List data, Uint8List signature) {
  final modulus = certificate.modulus;
  final exponent = certificate.exponent;
  if (modulus == null || exponent == null) throw const MailCryptoException(MailCryptoError.unsupported);
  final key = PublicKeyParameter<RSAPublicKey>(RSAPublicKey(modulus, exponent));
  final oid = algorithm[0].oid;
  try {
    if (oid == _oidPss) {
      // RSASSA-PSS-params: [0] hash, [1] MGF1 with its hash, [2] salt length (defaults SHA-1, 20).
      var hash = '1.3.14.3.2.26';
      var mgfHash = hash;
      var saltLength = 20;
      if (algorithm.children.length > 1 && algorithm[1].tag == 0x30) {
        for (final field in algorithm[1].children) {
          switch (field.tag) {
            case 0xa0:
              hash = field[0][0].oid;
            case 0xa1:
              mgfHash = field[0][1][0].oid;
            case 0xa2:
              saltLength = field[0].integer.toInt();
          }
        }
      }
      final verifier = PSSSigner(RSAEngine(), _digest(hash), _digest(mgfHash))
        ..init(false, ParametersWithSaltConfiguration(key, _secureRandom(), saltLength));
      return verifier.verifySignature(data, PSSSignature(signature));
    }
    if (!_pkcs1SignatureOids.contains(oid)) throw const MailCryptoException(MailCryptoError.unsupported);
    final hex = derOid(digestOid).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    final verifier = RSASigner(_digest(digestOid), hex)..init(false, key);
    return verifier.verifySignature(data, RSASignature(signature));
  } on MailCryptoException {
    rethrow;
  } on ArgumentError {
    // A signature of the wrong size or a broken block.
    return false;
  }
}
