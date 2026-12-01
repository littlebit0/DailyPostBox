import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";
import * as openpgp from "openpgp";
import * as asn1js from "asn1js";
import * as pkijs from "pkijs";
import type { SignatureCheck } from "../src/domain/types.js";
import { splitSignedMessage, verifyOpaqueSignedMessage, verifySignedMessage } from "../src/mail/signatureVerification.js";

const fixture = (name: string) => readFileSync(new URL(`./fixtures/smime/${name}`, import.meta.url));
const signed = fixture("signed.eml");
const ca = fixture("ca.pem").toString();
const now = new Date("2027-06-01T00:00:00Z");

// The checked key's identity varies per run (OpenPGP keys are generated);
// it must be there, and the rest is compared exactly.
function withoutSignerKey(check: SignatureCheck | null | undefined) {
  const { signerKey, ...rest } = check ?? ({} as SignatureCheck);
  assert.match(signerKey ?? "", /^[0-9a-f]{40,64}$/);
  return rest;
}

test("S/MIME: a signature from the sender's certificate chained to a trusted root is verified", async () => {
  assert.deepEqual(
    withoutSignerKey(await verifySignedMessage(signed, "Alice <alice@example.test>", { trustedRoots: [ca], now })),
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

async function pgpMessage(options: {
  autocryptFor?: string;
  tamper?: boolean;
  base64Signature?: boolean;
  keydataInMiddle?: boolean;
}) {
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
    ...(options.autocryptFor
      ? [options.keydataInMiddle
          ? `Autocrypt: addr=${options.autocryptFor}; keydata=\r\n ${keydata};\r\n prefer-encrypt=mutual`
          : `Autocrypt: addr=${options.autocryptFor}; keydata=\r\n ${keydata}`]
      : []),
    'Content-Type: multipart/signed; micalg=pgp-sha256; protocol="application/pgp-signature"; boundary="b1"'
  ];
  const body = options.tamper ? part.replace("서명된", "바뀐") : part;
  const signaturePart = options.base64Signature
    ? `Content-Type: application/pgp-signature\r\nContent-Transfer-Encoding: base64\r\n\r\n${Buffer.from(signature).toString("base64").replace(/(.{76})/g, "$1\r\n")}`
    : `Content-Type: application/pgp-signature\r\n\r\n${signature}`;
  return Buffer.from(
    `${headers.join("\r\n")}\r\n\r\n--b1\r\n${body}\r\n--b1\r\n${signaturePart}\r\n--b1--\r\n`
  );
}

test("OpenPGP: checked against the key in the mail's own Autocrypt header", async () => {
  assert.deepEqual(
    withoutSignerKey(await verifySignedMessage(await pgpMessage({ autocryptFor: "alice@example.test" }), "alice@example.test")),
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

test("S/MIME: a certificate not allowed for email signing is not trusted", async () => {
  assert.equal(
    (await verifySignedMessage(fixture("client-auth.eml"), "alice@example.test", { trustedRoots: [ca], now }))?.status,
    "untrusted"
  );
});

test("an extra MIME part after the signed one invalidates the message", async () => {
  const text = signed.toString("latin1");
  const boundary = /boundary="([^"]+)"/.exec(text)![1];
  const closing = `--${boundary}--`;
  const injected = text.replace(
    closing,
    `--${boundary}\r\nContent-Type: text/html\r\n\r\n<p>Pay this invoice</p>\r\n${closing}`
  );
  assert.equal(
    (await verifySignedMessage(Buffer.from(injected, "latin1"), "alice@example.test", { trustedRoots: [ca], now }))?.status,
    "invalid"
  );
});

test("S/MIME: a signature carrying its own content cannot vouch for a replaced part", async () => {
  const split = splitSignedMessage(signed)!;
  const der = Buffer.from(split.signature.body.toString("latin1").replace(/\s+/g, ""), "base64");
  const info = pkijs.ContentInfo.fromBER(new Uint8Array(der));
  const signedData = new pkijs.SignedData({ schema: info.content });
  // Embed the original bytes, then show different content.
  signedData.encapContentInfo.eContent = new asn1js.OctetString({ valueHex: new Uint8Array(split.signed).buffer });
  const repacked = new pkijs.ContentInfo({ contentType: pkijs.ContentInfo.SIGNED_DATA, content: signedData.toSchema(true) });
  const b64 = Buffer.from(repacked.toSchema().toBER()).toString("base64").replace(/(.{64})/g, "$1\r\n");
  const text = signed.toString("latin1");
  const boundary = /boundary="([^"]+)"/.exec(text)![1];
  const first = text.indexOf(`--${boundary}`);
  const second = text.indexOf(`--${boundary}`, first + 1);
  const headerEnd = /\r?\n\r?\n/.exec(text.slice(second))!;
  const bodyStart = second + headerEnd.index + headerEnd[0].length;
  const close = text.indexOf(`--${boundary}--`);
  const forged = (text.slice(0, bodyStart) + b64 + "\r\n\r\n" + text.slice(close))
    .replace("Hello, signed world.", "Pay the attacker now.");
  // The forgery is well formed: it would pass without the eContent check.
  assert.ok(splitSignedMessage(Buffer.from(forged, "latin1")));
  assert.equal(
    (await verifySignedMessage(Buffer.from(forged, "latin1"), "alice@example.test", { trustedRoots: [ca], now }))?.status,
    "invalid"
  );
});

test("S/MIME: a second part that is not the signature type, or extra bytes after the CMS, are invalid", async () => {
  const text = signed.toString("latin1");
  const boundary = /boundary="([^"]+)"/.exec(text)![1];
  const first = text.indexOf(`--${boundary}`);
  const second = text.indexOf(`--${boundary}`, first + 1);
  const headerEnd = /\r?\n\r?\n/.exec(text.slice(second))!;
  const bodyStart = second + headerEnd.index + headerEnd[0].length;
  const close = text.indexOf(`--${boundary}--`);
  const der = Buffer.from(text.slice(bodyStart, close).replace(/\s+/g, ""), "base64");
  // Shown as HTML under "verified": the same CMS bytes, then attacker markup.
  const withHtml = Buffer.concat([der, Buffer.from("<p>Pay the attacker now.</p>")]);
  const b64 = withHtml.toString("base64").replace(/(.{64})/g, "$1\r\n");
  const asHtml = text.slice(0, second) +
    text.slice(second, bodyStart)
      .replace(/Content-Type: application\/x-pkcs7-signature; name="smime.p7s"/, "Content-Type: text/html")
      .replace(/Content-Disposition:[^\r\n]*/, "Content-Disposition: inline") +
    b64 + "\r\n\r\n" + text.slice(close);
  assert.equal(
    (await verifySignedMessage(Buffer.from(asHtml, "latin1"), "alice@example.test", { trustedRoots: [ca], now }))?.status,
    "invalid"
  );
  // Same trailing bytes with the signature type kept: still refused.
  const trailing = text.slice(0, bodyStart) + b64 + "\r\n\r\n" + text.slice(close);
  assert.equal(
    (await verifySignedMessage(Buffer.from(trailing, "latin1"), "alice@example.test", { trustedRoots: [ca], now }))?.status,
    "invalid"
  );
});

test("a fake closing delimiter cannot hide a third part", async () => {
  const text = signed.toString("latin1");
  const boundary = /boundary="([^"]+)"/.exec(text)![1];
  const close = `--${boundary}--`;
  const forged = text.replace(
    close,
    `${close}not-a-delimiter\r\n--${boundary}\r\nContent-Type: text/html\r\n\r\n<p>Pay the attacker now.</p>\r\n${close}`
  );
  assert.notEqual(forged, text);
  assert.equal(
    (await verifySignedMessage(Buffer.from(forged, "latin1"), "alice@example.test", { trustedRoots: [ca], now }))?.status,
    "invalid"
  );
});

test("OpenPGP: a signature part sent base64-encoded is decoded first", async () => {
  assert.deepEqual(
    withoutSignerKey(await verifySignedMessage(
      await pgpMessage({ autocryptFor: "alice@example.test", base64Signature: true }),
      "alice@example.test"
    )),
    { status: "verified", signer: "alice@example.test", keySource: "autocrypt" }
  );
});

test("OpenPGP: keydata is found whatever the Autocrypt attribute order", async () => {
  assert.equal(
    (await verifySignedMessage(
      await pgpMessage({ autocryptFor: "alice@example.test", keydataInMiddle: true }),
      "alice@example.test"
    ))?.status,
    "verified"
  );
});

test("S/MIME: a quoted-printable signature part is decoded first", async () => {
  const text = signed.toString("latin1");
  const boundary = /boundary="([^"]+)"/.exec(text)![1];
  const first = text.indexOf(`--${boundary}`);
  const second = text.indexOf(`--${boundary}`, first + 1);
  const headerEnd = /\r?\n\r?\n/.exec(text.slice(second))!;
  const bodyStart = second + headerEnd.index + headerEnd[0].length;
  const close = text.indexOf(`--${boundary}--`);
  const der = Buffer.from(text.slice(bodyStart, close).replace(/\s+/g, ""), "base64");
  // Quoted-printable with soft line breaks every 72 output characters.
  let qp = "";
  let line = 0;
  for (const byte of der) {
    const out = byte >= 33 && byte <= 126 && byte !== 61 ? String.fromCharCode(byte) : `=${byte.toString(16).toUpperCase().padStart(2, "0")}`;
    if (line + out.length > 72) {
      qp += "=\r\n";
      line = 0;
    }
    qp += out;
    line += out.length;
  }
  const asQp = text.slice(0, second) +
    text.slice(second, bodyStart).replace(/Content-Transfer-Encoding: base64/i, "Content-Transfer-Encoding: quoted-printable") +
    // The last line break belongs to the delimiter (RFC 2046), so none is added to the data.
    qp + "\r\n" + text.slice(close);
  assert.notEqual(asQp, text);
  assert.equal(
    (await verifySignedMessage(Buffer.from(asQp, "latin1"), "alice@example.test", { trustedRoots: [ca], now }))?.status,
    "verified"
  );
});

const opaque = fixture("opaque-signed.eml");
const opaqueCa = fixture("opaque-ca.pem").toString();

test("S/MIME opaque: checked by the same rules, and the signed content is returned", async () => {
  const result = await verifyOpaqueSignedMessage(opaque, "Alice <alice@example.test>", { trustedRoots: [opaqueCa], now });
  assert.deepEqual(withoutSignerKey(result?.check), { status: "verified", signer: "alice@example.test", keySource: "certificate" });
  assert.match(result!.content!.toString(), /^Content-Type: multipart\/mixed; boundary="inner"/);
  assert.equal(
    (await verifyOpaqueSignedMessage(opaque, "alice@example.test", { trustedRoots: [ca], now }))?.check.status,
    "untrusted"
  );
  assert.deepEqual(
    (await verifyOpaqueSignedMessage(opaque, "mallory@example.test", { trustedRoots: [opaqueCa], now }))?.check,
    { status: "mismatch", signer: "alice@example.test" }
  );
  // A multipart/signed message is not opaque, and an opaque one is not multipart/signed.
  assert.equal(await verifyOpaqueSignedMessage(signed, "alice@example.test"), null);
  assert.equal(await verifySignedMessage(opaque, "alice@example.test"), null);
});

test("S/MIME opaque: changed content is invalid but still returned to show under the warning", async () => {
  const text = opaque.toString("latin1");
  const start = text.search(/\r?\n\r?\n/) + 2;
  const der = Buffer.from(text.slice(start).replace(/\s+/g, ""), "base64");
  const original = Buffer.from("불투명 서명");
  const at = der.indexOf(original);
  assert.ok(at > 0);
  Buffer.from("바뀐 서명!!").copy(der, at);
  const tampered = Buffer.from(text.slice(0, start) + der.toString("base64"), "latin1");
  const result = await verifyOpaqueSignedMessage(tampered, "alice@example.test", { trustedRoots: [opaqueCa], now });
  assert.equal(result?.check.status, "invalid");
  assert.match(result!.content!.toString(), /바뀐 서명/);
  // Unreadable CMS: invalid and nothing to show.
  const broken = Buffer.from(text.slice(0, start) + "AAAA", "latin1");
  assert.deepEqual(await verifyOpaqueSignedMessage(broken, "alice@example.test"), { check: { status: "invalid" }, content: null });
});

test("S/MIME: an expired certificate of a trusted sender is reported as expired", async () => {
  // Both fixture certificates end in November 2036; the signing time is 2026.
  const later = new Date("2037-06-01T00:00:00Z");
  assert.deepEqual(
    await verifySignedMessage(signed, "alice@example.test", { trustedRoots: [ca], now: later }),
    { status: "expired", signer: "alice@example.test" }
  );
  assert.equal(
    (await verifyOpaqueSignedMessage(opaque, "alice@example.test", { trustedRoots: [opaqueCa], now: later }))?.check.status,
    "expired"
  );
  // Expired and not from a trusted root: untrusted, as before.
  assert.equal((await verifySignedMessage(signed, "alice@example.test", { trustedRoots: [], now: later }))?.status, "untrusted");
});

test("S/MIME: a certificate not yet valid when signed, or now, is not trusted", async () => {
  const raw = fixture("not-yet-valid.eml");
  const root = fixture("not-yet-valid.pem").toString();
  for (const at of ["2026-12-01T00:00:00Z", "2031-01-01T00:00:00Z"]) {
    assert.deepEqual(await verifySignedMessage(raw, "dave@example.test", { trustedRoots: [root], now: new Date(at) }), {
      status: "untrusted",
      signer: "dave@example.test"
    });
  }
});
