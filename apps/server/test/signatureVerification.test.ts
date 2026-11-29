import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";
import * as openpgp from "openpgp";
import { splitSignedMessage, verifySignedMessage } from "../src/mail/signatureVerification.js";

const fixture = (name: string) => readFileSync(new URL(`./fixtures/smime/${name}`, import.meta.url));
const signed = fixture("signed.eml");
const ca = fixture("ca.pem").toString();
const now = new Date("2027-06-01T00:00:00Z");

test("S/MIME: a signature from the sender's certificate chained to a trusted root is verified", async () => {
  assert.deepEqual(
    await verifySignedMessage(signed, "Alice <alice@example.test>", { trustedRoots: [ca], now }),
    { status: "verified", signer: "alice@example.test", keySource: "certificate" }
  );
});

test("S/MIME: untrusted root, another sender, or changed content are reported", async () => {
  assert.equal((await verifySignedMessage(signed, "alice@example.test", { trustedRoots: [], now }))?.status, "untrusted");
  assert.deepEqual(
    await verifySignedMessage(signed, "mallory@example.test", { trustedRoots: [ca], now }),
    { status: "mismatch", signer: "alice@example.test" }
  );
  const tampered = Buffer.from(signed.toString("latin1").replace("Hello, signed world.", "Hello, signed w0rld."), "latin1");
  assert.equal((await verifySignedMessage(tampered, "alice@example.test", { trustedRoots: [ca], now }))?.status, "invalid");
});

test("not multipart/signed gives null", async () => {
  assert.equal(await verifySignedMessage(Buffer.from("Content-Type: text/plain\r\n\r\nhi"), "a@example.test"), null);
});

async function pgpMessage(options: { autocryptFor?: string; tamper?: boolean }) {
  const { privateKey, publicKey } = await openpgp.generateKey({
    type: "ecc",
    curve: "curve25519Legacy",
    userIDs: [{ email: "alice@example.test" }],
    format: "object"
  });
  const part = "Content-Type: text/plain; charset=utf-8\r\n\r\n안녕하세요, 서명된 메일입니다.\r\n";
  const signature = await openpgp.sign({
    message: await openpgp.createMessage({ binary: Buffer.from(part) }),
    signingKeys: privateKey,
    detached: true
  });
  const keydata = Buffer.from(publicKey.write()).toString("base64").replace(/(.{70})/g, "$1\r\n ");
  const headers = [
    "From: alice@example.test",
    ...(options.autocryptFor ? [`Autocrypt: addr=${options.autocryptFor}; keydata=\r\n ${keydata}`] : []),
    'Content-Type: multipart/signed; micalg=pgp-sha256; protocol="application/pgp-signature"; boundary="b1"'
  ];
  const body = options.tamper ? part.replace("서명된", "바뀐") : part;
  return Buffer.from(
    `${headers.join("\r\n")}\r\n\r\n--b1\r\n${body}\r\n--b1\r\nContent-Type: application/pgp-signature\r\n\r\n${signature}\r\n--b1--\r\n`
  );
}

test("OpenPGP: checked against the key in the mail's own Autocrypt header", async () => {
  assert.deepEqual(
    await verifySignedMessage(await pgpMessage({ autocryptFor: "alice@example.test" }), "alice@example.test"),
    { status: "verified", signer: "alice@example.test", keySource: "autocrypt" }
  );
  assert.equal(
    (await verifySignedMessage(await pgpMessage({ autocryptFor: "alice@example.test", tamper: true }), "alice@example.test"))?.status,
    "invalid"
  );
  // No key, or a key for another address: nothing to check with.
  assert.equal((await verifySignedMessage(await pgpMessage({}), "alice@example.test"))?.status, "unknown_signer");
  assert.equal(
    (await verifySignedMessage(await pgpMessage({ autocryptFor: "bob@example.test" }), "alice@example.test"))?.status,
    "unknown_signer"
  );
});

test("the signed part keeps its bytes exactly", () => {
  const split = splitSignedMessage(signed)!;
  assert.match(split.signed.toString(), /^Content-Type: text\/plain; charset=utf-8\r?\n\r?\nHello, signed world\.\r?\n?$/);
});
