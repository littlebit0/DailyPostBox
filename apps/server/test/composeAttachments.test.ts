import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import nodemailer from "nodemailer";
import type { MailAccount, OutgoingMessageDraft } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { SendQueue } from "../src/mail/SendQueue.js";
import { mailOptions } from "../src/mail/SmtpSender.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";

async function setup(fail = false) {
  const now = new Date();
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "account-1",
    userId: "demo-user",
    providerId: "naver",
    emailAddress: "user@example.com",
    authMode: "app-password",
    incomingProtocol: "imap",
    encryptedSecretRef: "app-password",
    createdAt: now,
    updatedAt: now
  } as MailAccount);
  const sent: OutgoingMessageDraft[] = [];
  const bodies: string[] = [];
  const sender = {
    send: async (_account: MailAccount, draft: OutgoingMessageDraft) => {
      if (fail) throw new Error("SMTP down");
      sent.push(draft);
      // The queue drops the bytes once the attempt ends; read them at send time.
      for (const item of draft.attachments ?? []) bodies.push(item.content?.toString() ?? "");
      return { accepted: [], rejected: [] };
    }
  };
  const sendQueue = new SendQueue(sender as never, () => undefined);
  const app = Fastify();
  await registerRoutes(app, { accounts, sender: sender as never, sendQueue } as never);
  const send = (attachments: unknown) =>
    app.inject({
      method: "POST",
      url: "/mail/send",
      payload: { accountId: "account-1", to: ["a@example.com"], subject: "files", delaySeconds: 0, attachments }
    });
  const settle = () => new Promise((resolve) => setTimeout(resolve, 30));
  return { app, sent, bodies, send, settle };
}

test("composer attachments are decoded and sent", async () => {
  const { sent, bodies, send, settle } = await setup();
  const response = await send([
    { filename: "보고서.pdf", contentType: "application/pdf", data: Buffer.from("pdf bytes").toString("base64") }
  ]);
  assert.equal(response.statusCode, 202);
  await settle();
  const [file] = sent[0].attachments ?? [];
  assert.equal(file.filename, "보고서.pdf");
  assert.equal(file.size, 9);
  assert.deepEqual(bodies, ["pdf bytes"]);
  // Released after the attempt, so finished sends do not hold 25 MB each.
  assert.equal(file.content, undefined);
});

test("attachments over 25 MB in total are refused before queueing", async () => {
  const { sent, send, settle } = await setup();
  const big = Buffer.alloc(13 * 1024 * 1024).toString("base64");
  const response = await send([
    { filename: "a.bin", data: big },
    { filename: "b.bin", data: big }
  ]);
  assert.equal(response.statusCode, 413);
  assert.equal(response.json().code, "too_large");
  await settle();
  assert.equal(sent.length, 0);
});

test("non-base64 data is rejected", async () => {
  const { send } = await setup();
  const response = await send([{ filename: "a.txt", data: "not base64!" }]);
  assert.notEqual(response.statusCode, 202);
});

test("a failed send keeps the attachment names but not the bytes", async () => {
  const { app, send, settle } = await setup(true);
  const { id } = (await send([
    { filename: "a.txt", contentType: "text/plain", data: Buffer.from("hello").toString("base64") }
  ])).json();
  await settle();
  const status = await app.inject({ url: `/mail/send/${id}` });
  assert.equal(status.json().status, "failed");
  assert.deepEqual(status.json().draft.attachments, [
    { filename: "a.txt", contentType: "text/plain", size: 5 }
  ]);
});

test("a cancelled send releases its attachment bytes", async () => {
  const sender = { send: async () => ({ accepted: [], rejected: [] }) };
  const queue = new SendQueue(sender as never, () => undefined);
  const draft: OutgoingMessageDraft = {
    accountId: "account-1",
    to: ["a@example.com"],
    subject: "files",
    attachments: [{ filename: "a.bin", contentType: "application/octet-stream", size: 3, content: Buffer.from("abc") }]
  };
  const { id } = queue.enqueue({ id: "account-1" } as MailAccount, draft, 30);
  assert.equal(queue.cancel(id), "cancelled");
  assert.equal(draft.attachments?.[0].content, undefined);
  await queue.flush();
});

test("SMTP message carries composer attachments", async () => {
  const transport = nodemailer.createTransport({ streamTransport: true, buffer: true } as never);
  const info = await transport.sendMail(mailOptions(
    { emailAddress: "a1@example.test" },
    {
      accountId: "a1",
      to: ["x@example.test"],
      subject: "files",
      text: "see attached",
      attachments: [{ filename: "a.txt", contentType: "text/plain", size: 5, content: Buffer.from("hello") }]
    }
  )) as unknown as { message: Buffer };
  const raw = info.message.toString();
  assert.match(raw, /filename=a\.txt/);
  assert.match(raw, /aGVsbG8=/);
});
