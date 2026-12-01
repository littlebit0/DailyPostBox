import assert from "node:assert/strict";
import test from "node:test";
import * as openpgp from "openpgp";
import { verifySignedMessage } from "../src/mail/signatureVerification.js";

// Test-only keys generated per run: GnuPG and Thunderbird keys usually sign
// with a signing subkey, not the primary key.
async function subkeyKey(date = new Date(), signingExpiry = 0) {
  const { privateKey } = await openpgp.generateKey({
    type: "ecc",
    curve: "curve25519Legacy",
    userIDs: [{ email: "alice@example.test" }],
    subkeys: [{ sign: true, keyExpirationTime: signingExpiry }, {}],
    date,
    format: "object"
  });
  return privateKey;
}

const part = "Content-Type: text/plain; charset=utf-8\r\n\r\n하위키로 서명한 메일입니다.\r\n";

async function signedMail(
  signingKey: openpgp.PrivateKey,
  autocryptKey: openpgp.PublicKey,
  options: { date?: Date; tamper?: boolean } = {}
) {
  const signature = await openpgp.sign({
    message: await openpgp.createMessage({ binary: Buffer.from(part) }),
    signingKeys: signingKey,
    detached: true,
    date: options.date
  });
  const keydata = Buffer.from(autocryptKey.write()).toString("base64").replace(/(.{70})/g, "$1\r\n ");
  const body = options.tamper ? part.replace("서명한", "바꾼") : part;
  return {
    issuer: (await openpgp.readSignature({ armoredSignature: signature })).getSigningKeyIDs()[0].toHex(),
    raw: Buffer.from(
      `From: alice@example.test\r\nAutocrypt: addr=alice@example.test; keydata=\r\n ${keydata}\r\n` +
        'Content-Type: multipart/signed; micalg=pgp-sha256; protocol="application/pgp-signature"; boundary="b1"\r\n\r\n' +
        `--b1\r\n${body}\r\n--b1\r\nContent-Type: application/pgp-signature\r\n\r\n${signature}\r\n--b1--\r\n`
    )
  };
}

test("OpenPGP: a signature from a signing subkey is checked against its primary key", async () => {
  const key = await subkeyKey();
  const { issuer, raw } = await signedMail(key, key.toPublic());
  assert.equal(issuer, key.subkeys[0].getKeyID().toHex());
  const check = await verifySignedMessage(raw, "alice@example.test");
  assert.equal(check?.status, "verified");
  assert.equal(check?.signerKey, key.getFingerprint());
  const changed = await signedMail(key, key.toPublic(), { tamper: true });
  assert.equal((await verifySignedMessage(changed.raw, "alice@example.test"))?.status, "invalid");
});

test("OpenPGP: a revoked signing subkey or key is invalid", async () => {
  const key = await subkeyKey();
  const revokedSubkey = key.clone(true);
  revokedSubkey.subkeys[0] = await revokedSubkey.subkeys[0].revoke(revokedSubkey.keyPacket);
  const { publicKey: revokedKey } = await openpgp.revokeKey({ key, format: "object" });
  for (const published of [revokedSubkey.toPublic(), revokedKey]) {
    const { raw } = await signedMail(key, published);
    assert.equal((await verifySignedMessage(raw, "alice@example.test"))?.status, "invalid");
  }
});

test("OpenPGP: a signing subkey that has expired since signing is expired", async () => {
  const created = new Date("2026-01-01T00:00:00Z");
  const key = await subkeyKey(created, 3600);
  const { raw } = await signedMail(key, key.toPublic(), { date: new Date("2026-01-01T00:10:00Z") });
  assert.deepEqual(await verifySignedMessage(raw, "alice@example.test", { now: new Date("2026-06-01T00:00:00Z") }), {
    status: "expired",
    signer: "alice@example.test"
  });
  const changed = await signedMail(key, key.toPublic(), { date: new Date("2026-01-01T00:10:00Z"), tamper: true });
  assert.equal(
    (await verifySignedMessage(changed.raw, "alice@example.test", { now: new Date("2026-06-01T00:00:00Z") }))?.status,
    "invalid"
  );
});
