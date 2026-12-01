/// Why a key import or a decryption failed; the UI words each one.
enum MailCryptoError {
  /// No key of the right kind has been imported on this device.
  noKeys,

  /// Imported keys exist, but none is a recipient of this message.
  noMatchingKey,

  /// A valid message or key using an algorithm this app does not handle.
  unsupported,

  /// The message or file is not well formed.
  damaged,

  /// The encrypted source could not be fetched from the server.
  unavailable,

  /// The password or passphrase for the key file is wrong.
  wrongPassword,

  /// The file holds no private key (a certificate or public key only).
  noPrivateKey,

  /// A private key was given where someone's public key or certificate belongs.
  notPublicKey,

  /// The OpenPGP public key has been revoked by its owner.
  revokedKey,
}

class MailCryptoException implements Exception {
  const MailCryptoException(this.error);
  final MailCryptoError error;

  @override
  String toString() => 'MailCryptoException(${error.name})';
}
