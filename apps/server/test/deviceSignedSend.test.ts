import assert from "node:assert/strict";
import test from "node:test";
import { readFileSync } from "node:fs";
import Fastify from "fastify";
import nodemailer from "nodemailer";
import type { MailAccount, OutgoingMessageDraft } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { SendQueue } from "../src/mail/SendQueue.js";
import { ScheduledSendStore } from "../src/mail/ScheduledSendStore.js";
import { mailOptions } from "../src/mail/SmtpSender.js";
import { verifySignedMessage } from "../src/mail/signatureVerification.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";

// Messages the app built and signed on the device with TEST-ONLY keys
// (apps/client/test/mail_send_crypto_test.dart writes them with
// WRITE_SERVER_FIXTURES=1). mail-ca.pem is the test-only CA that issued the S/MIME certificate.
const fixture = (name: string) => readFileSync(new URL(`./fixtures/device-signed/${name}`, import.meta.url));
const smimeSigned = fixture("smime-signed.eml");
const pgpSigned = fixture("pgp-signed.eml");
const encrypted = fixture("smime-signed-encrypted.eml");
const mailCa = fixture("mail-ca.pem").toString();
const now = new Date("2027-06-01T00:00:00Z");
// The keys the app itself computes for these messages (written with them):
// the server must name the same key the app would then save.
const signerKeys = JSON.parse(fixture("signer-keys.json").toString()) as { smime: string; smimeChain: string; openpgp: string };

test("the server's signature check verifies S/MIME mail signed on the device", async () => {
  assert.deepEqual(
    await verifySignedMessage(smimeSigned, "alice@example.test", { trustedRoots: [mailCa], now }),
    { status: "verified", signer: "alice@example.test", keySource: "certificate", signerKey: signerKeys.smime }
  );
  const changed = Buffer.from(smimeSigned.toString("latin1").replace(/(\r\n\r\n[A-Za-z0-9+/]{10})[A-Za-z]/, "$1A"), "latin1");
  assert.notEqual((await verifySignedMessage(changed, "alice@example.test", { trustedRoots: [mailCa], now }))?.status, "verified");
});

test("a signature made through an intermediate CA carries it, so only the root needs trusting", async () => {
  const chained = fixture("smime-signed-chain.eml");
  const root = fixture("chain-root.pem").toString();
  assert.deepEqual(
    await verifySignedMessage(chained, "alice@example.test", { trustedRoots: [root], now }),
    { status: "verified", signer: "alice@example.test", keySource: "certificate", signerKey: signerKeys.smimeChain }
  );
});

test("the server's signature check verifies PGP/MIME mail signed on the device", async () => {
  assert.deepEqual(
    await verifySignedMessage(pgpSigned, "alice@example.test"),
    { status: "verified", signer: "alice@example.test", keySource: "autocrypt", signerKey: signerKeys.openpgp }
  );
});

async function setup(fail = false) {
  const created = new Date();
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "account-1",
    userId: "demo-user",
    providerId: "naver",
    emailAddress: "alice@example.test",
    authMode: "app-password",
    incomingProtocol: "imap",
    encryptedSecretRef: "app-password",
    createdAt: created,
    updatedAt: created
  } as MailAccount);
  const sent: Array<{ draft: OutgoingMessageDraft; raw?: Buffer }> = [];
  const sender = {
    send: async (_account: MailAccount, draft: OutgoingMessageDraft) => {
      if (fail) throw new Error("SMTP down");
      // The queue drops the bytes once the attempt ends; copy them at send time.
      sent.push({ draft, raw: draft.raw && Buffer.from(draft.raw) });
      return { accepted: draft.to, rejected: [] };
    }
  };
  const sendQueue = new SendQueue(sender as never, () => undefined);
  const app = Fastify();
  const scheduled = new ScheduledSendStore(undefined);
  await registerRoutes(app, { accounts, sender: sender as never, sendQueue, scheduled } as never);
  const send = (raw: Buffer, extra: Record<string, unknown> = {}) =>
    app.inject({
      method: "POST",
      url: "/mail/send-raw",
      payload: {
        accountId: "account-1",
        to: ["bob@example.test"],
        bcc: ["carol@example.test"],
        subject: "secure",
        delaySeconds: 0,
        raw: raw.toString("base64"),
        ...extra
      }
    });
  const settle = () => new Promise((resolve) => setTimeout(resolve, 30));
  return { app, sent, send, settle, scheduled };
}

test("device-built mail is relayed byte for byte, Bcc only in the envelope", async () => {
  const { sent, send, settle } = await setup();
  for (const raw of [smimeSigned, pgpSigned, encrypted]) {
    const response = await send(raw);
    assert.equal(response.statusCode, 202);
  }
  await settle();
  assert.equal(sent.length, 3);
  assert.deepEqual(sent[2].raw, encrypted);
  // Released after the attempt, like attachment bytes.
  assert.equal(sent[0].draft.raw, undefined);

  const options = mailOptions({ emailAddress: "alice@example.test" }, { ...sent[0].draft, raw: sent[0].raw });
  assert.deepEqual(options.envelope, {
    from: "alice@example.test",
    to: ["bob@example.test", "carol@example.test"]
  });
  const transport = nodemailer.createTransport({ streamTransport: true, buffer: true } as never);
  const info = await transport.sendMail(options as never) as unknown as { message: Buffer };
  assert.deepEqual(info.message, smimeSigned);
  assert.ok(!info.message.toString("latin1").toLowerCase().includes("carol@example.test"));
  // The device's own Message-ID is what follow-ups refer to.
  assert.match(sent[0].draft.rawMessageId ?? "", /^<[0-9a-f]{32}@example\.test>$/);
});

test("anything but signed or encrypted mail from the account's address is refused", async () => {
  const { send, settle, sent } = await setup();
  const plain = Buffer.from("From: alice@example.test\r\nTo: bob@example.test\r\nContent-Type: text/plain\r\n\r\nhi\r\n");
  const otherSender = Buffer.from(smimeSigned.toString("latin1").replace("From: alice@example.test", "From: mallory@example.test"), "latin1");
  const withBcc = Buffer.from(smimeSigned.toString("latin1").replace("From: alice", "Bcc: carol@example.test\r\nFrom: alice"), "latin1");
  const bareLf = Buffer.from(smimeSigned.toString("latin1").replace(/\r\n/g, "\n"), "latin1");
  for (const raw of [plain, otherSender, withBcc, bareLf]) {
    const response = await send(raw);
    assert.equal(response.statusCode, 400);
    assert.equal(response.json().code, "invalid_raw");
  }
  assert.equal((await send(smimeSigned, { accountId: "nope" })).statusCode, 404);
  assert.notEqual((await send(smimeSigned, { raw: "not base64!" })).statusCode, 202);
  await settle();
  assert.equal(sent.length, 0);
});

test("a retry with the same key and an undo within the delay", async () => {
  const { app, send, settle, sent } = await setup();
  const first = (await send(smimeSigned, { delaySeconds: 5, idempotencyKey: "key-12345678" })).json();
  const again = (await send(smimeSigned, { delaySeconds: 5, idempotencyKey: "key-12345678" })).json();
  assert.equal(again.id, first.id);
  const cancelled = await app.inject({ method: "POST", url: `/mail/send/${first.id}/cancel` });
  assert.equal(cancelled.json().status, "cancelled");
  await settle();
  assert.equal(sent.length, 0);
});

test("a failed send reports its draft without the message bytes", async () => {
  const { app, send, settle } = await setup(true);
  const { id } = (await send(encrypted)).json();
  await settle();
  const status = (await app.inject({ url: `/mail/send/${id}` })).json();
  assert.equal(status.status, "failed");
  assert.equal(status.draft.raw, undefined);
  assert.deepEqual(status.draft.to, ["bob@example.test"]);
});

test("signed or encrypted mail cannot be scheduled", async () => {
  const { app, scheduled } = await setup();
  const response = await app.inject({
    method: "POST",
    url: "/mail/schedule",
    payload: {
      accountId: "account-1",
      to: ["bob@example.test"],
      subject: "later",
      sendAt: new Date(Date.now() + 3_600_000).toISOString(),
      raw: encrypted.toString("base64")
    }
  });
  assert.equal(response.statusCode, 400);
  assert.equal(response.json().code, "raw_unsupported");
  assert.equal(scheduled.countFor("account-1"), 0);
});
