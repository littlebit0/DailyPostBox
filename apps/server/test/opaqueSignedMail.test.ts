import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";
import { Readable } from "node:stream";
import { ImapReceiver, parseSignedContent } from "../src/mail/ImapReceiver.js";
import { sanitizeHtml } from "../src/mail/safeHtml.js";

const opaque = readFileSync(new URL("./fixtures/smime/opaque-signed.eml", import.meta.url));

const opaqueStructure = {
  type: "application/x-pkcs7-mime",
  parameters: { "smime-type": "signed-data", name: "smime.p7m" },
  disposition: "attachment",
  dispositionParameters: { filename: "smime.p7m" },
  encoding: "base64",
  size: opaque.length
};

function receiverWith(structure: object, source: Buffer) {
  const receiver = new ImapReceiver({} as never, {} as never);
  const client = {
    connect: async () => undefined,
    mailboxOpen: async () => undefined,
    fetchOne: async () => ({
      bodyStructure: structure,
      envelope: { from: [{ address: "alice@example.test" }] }
    }),
    // No part: the whole source (signature check). A part: that body part.
    download: async (_id: string, part?: string) => ({
      content: Readable.from([part === undefined ? source : Buffer.alloc(0)])
    }),
    logout: async () => undefined
  };
  (receiver as unknown as { createClient: () => Promise<unknown> }).createClient = async () => client;
  return receiver;
}

test("opaque S/MIME: the signed content is shown as an ordinary message", async () => {
  const receiver = receiverWith(opaqueStructure, opaque);
  const content = await receiver.fetchMessageContent({} as never, "INBOX", "7");
  assert.equal(content.text, "안녕하세요, 불투명 서명 메일입니다.");
  // The test CA is not a system root, so the signature reads untrusted.
  assert.equal(content.security.signed, "smime");
  assert.equal(content.security.signature?.status, "untrusted");
  // HTML stays raw until sanitizeHtml, which drops the script.
  assert.match(content.html ?? "", /<b>불투명 서명<\/b>/);
  const safe = sanitizeHtml(content.html!).html;
  assert.doesNotMatch(safe, /script|alert/);
  assert.match(safe, /불투명 서명/);
  assert.deepEqual(content.links.map((link) => link.url), ["https://example.test/docs"]);
  // The inner attachment replaces the smime.p7m wrapper.
  assert.deepEqual(content.attachments, [
    { part: "0.1", filename: "note.txt", contentType: "text/plain", size: 13 }
  ]);

  const download = await receiver.downloadAttachment({} as never, "INBOX", "7", "0.1");
  assert.equal(download?.filename, "note.txt");
  const chunks: Buffer[] = [];
  for await (const chunk of download!.stream) chunks.push(Buffer.from(chunk));
  assert.equal(Buffer.concat(chunks).toString(), "attached note");
  assert.equal(await receiver.downloadAttachment({} as never, "INBOX", "7", "0.2"), null);
});

test("opaque S/MIME: changed content is still shown, under an invalid signature", async () => {
  const text = opaque.toString("latin1");
  const start = text.search(/\r?\n\r?\n/) + 2;
  const der = Buffer.from(text.slice(start).replace(/\s+/g, ""), "base64");
  const at = der.indexOf(Buffer.from("불투명 서명"));
  Buffer.from("바뀐 서명!!").copy(der, at);
  const tampered = Buffer.from(text.slice(0, start) + der.toString("base64"), "latin1");
  const content = await receiverWith(opaqueStructure, tampered).fetchMessageContent({} as never, "INBOX", "7");
  assert.equal(content.security.signature?.status, "invalid");
  assert.equal(content.security.verified, false);
  assert.match(content.text, /바뀐 서명/);
});

test("encrypted mail has no readable body and is marked encrypted", async () => {
  const smime = await receiverWith(
    {
      type: "application/pkcs7-mime",
      parameters: { "smime-type": "enveloped-data", name: "smime.p7m" },
      disposition: "attachment",
      dispositionParameters: { filename: "smime.p7m" }
    },
    Buffer.alloc(0)
  ).fetchMessageContent({} as never, "INBOX", "8");
  assert.equal(smime.text, "");
  assert.equal(smime.html, undefined);
  assert.equal(smime.security.encrypted, "smime");

  const pgp = await receiverWith(
    {
      type: "multipart/encrypted",
      parameters: { protocol: "application/pgp-encrypted" },
      childNodes: [
        { type: "application/pgp-encrypted", part: "1" },
        { type: "application/octet-stream", part: "2", parameters: { name: "encrypted.asc" } }
      ]
    },
    Buffer.alloc(0)
  ).fetchMessageContent({} as never, "INBOX", "9");
  assert.equal(pgp.text, "");
  assert.equal(pgp.security.encrypted, "openpgp");
});

test("an oversized HTML body inside signed content does not fail the message", async () => {
  const big = `<p>${"a".repeat(2_200_000)}</p>`;
  const entity = Buffer.from(
    'Content-Type: multipart/mixed; boundary="m"\r\n\r\n' +
      // A text part first: mailparser then converts the HTML to text too,
      // which is what throws for HTML over the limit.
      '--m\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n안녕하세요\r\n' +
      '--m\r\nContent-Type: text/html; charset=utf-8\r\n\r\n' + big + "\r\n" +
      '--m\r\nContent-Type: application/octet-stream; name="a.bin"\r\nContent-Disposition: attachment; filename="a.bin"\r\nContent-Transfer-Encoding: base64\r\n\r\nAAEC\r\n' +
      "--m--\r\n"
  );
  const result = await parseSignedContent(entity);
  assert.equal(result.truncated, true);
  assert.equal(result.html, undefined);
  assert.match(result.text, /안녕하세요/);
  assert.deepEqual(result.attachments.map((item) => item.part), ["0.1"]);
});

test("an oversized plain text body inside signed content is cut at the body limit", async () => {
  const entity = Buffer.from(
    "Content-Type: text/plain; charset=utf-8\r\n\r\n" + "가나다라\n".repeat(200_000)
  );
  const result = await parseSignedContent(entity);
  assert.equal(result.truncated, true);
  assert.ok(Buffer.byteLength(result.text) <= ImapReceiver.maxBodyBytes);
  assert.ok(!result.text.includes("�"));
});
