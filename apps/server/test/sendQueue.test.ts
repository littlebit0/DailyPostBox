import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import type { MailAccount } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { SendQueue } from "../src/mail/SendQueue.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";

async function setup() {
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
    syncStatus: "idle",
    createdAt: now,
    updatedAt: now
  } as MailAccount);
  const sent: string[] = [];
  const sender = {
    send: async (_a: MailAccount, draft: { subject: string }) => {
      sent.push(draft.subject);
      return { accepted: [], rejected: [] };
    }
  };
  const errors: unknown[] = [];
  const sendQueue = new SendQueue(sender as never, (e) => errors.push(e));
  const app = Fastify();
  await registerRoutes(app, { accounts, sender: sender as never, sendQueue } as never);
  const post = (delaySeconds: number) =>
    app.inject({
      method: "POST",
      url: "/mail/send",
      payload: { accountId: "account-1", to: ["a@example.com"], subject: "hi", delaySeconds }
    });
  return { app, sent, errors, sendQueue, post };
}

test("cancel before delay prevents sending", async () => {
  const { app, sent, post } = await setup();
  const { id } = (await post(30)).json();
  const cancel = await app.inject({ method: "POST", url: `/mail/send/${id}/cancel` });
  assert.equal(cancel.statusCode, 200);
  await new Promise((r) => setTimeout(r, 20));
  assert.deepEqual(sent, []);
});

test("delay 0 sends, later cancel returns 409", async () => {
  const { app, sent, post } = await setup();
  const { id } = (await post(0)).json();
  await new Promise((r) => setTimeout(r, 30));
  assert.deepEqual(sent, ["hi"]);
  const cancel = await app.inject({ method: "POST", url: `/mail/send/${id}/cancel` });
  assert.equal(cancel.statusCode, 409);
});

test("unknown id 404 and invalid delay rejected", async () => {
  const { app, post } = await setup();
  const cancel = await app.inject({ method: "POST", url: "/mail/send/nope/cancel" });
  assert.equal(cancel.statusCode, 404);
  assert.notEqual((await post(7)).statusCode, 202);
});

test("flush sends pending mail once and reports failures", async () => {
  const { sent, sendQueue, post } = await setup();
  await post(30);
  await sendQueue.flush();
  await sendQueue.flush();
  assert.deepEqual(sent, ["hi"]);
});

test("flush awaits an in-flight send without sending twice", async () => {
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  const sent: string[] = [];
  const sender = { send: async (_a: unknown, d: { subject: string }) => { sent.push(d.subject); await gate; } };
  const queue = new SendQueue(sender as never);
  queue.enqueue({} as MailAccount, { subject: "x" } as never, 0);
  await new Promise((r) => setTimeout(r, 10));
  let flushed = false;
  const flushing = queue.flush().then(() => (flushed = true));
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(flushed, false);
  release();
  await flushing;
  assert.deepEqual(sent, ["x"]);
});

test("cancelled entries are removed after retention", async () => {
  const queue = new SendQueue({ send: async () => undefined } as never, undefined, 10);
  const { id } = queue.enqueue({} as MailAccount, {} as never, 30);
  assert.equal(queue.cancel(id), "cancelled");
  await new Promise((r) => setTimeout(r, 40));
  assert.equal(queue.cancel(id), undefined);
});

test("enqueue over per-account or total limit is rejected with 429", async () => {
  const sender = { send: async () => undefined };
  const queue = new SendQueue(sender as never, undefined, 60_000, { maxPendingPerAccount: 2, maxEntries: 3 });
  const app = Fastify();
  const accounts = new InMemoryAccountRepository();
  const now = new Date();
  for (const id of ["a", "b"]) {
    await accounts.addAccount({ id, userId: "u", providerId: "naver", emailAddress: `${id}@example.com`,
      authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "x", syncStatus: "idle",
      createdAt: now, updatedAt: now } as MailAccount);
  }
  await registerRoutes(app, { accounts, sender: sender as never, sendQueue: queue } as never);
  const post = (accountId: string) =>
    app.inject({ method: "POST", url: "/mail/send", payload: { accountId, to: ["x@example.com"], subject: "s", delaySeconds: 30 } });
  assert.equal((await post("a")).statusCode, 202);
  assert.equal((await post("a")).statusCode, 202);
  assert.equal((await post("a")).statusCode, 429);
  assert.equal((await post("b")).statusCode, 202);
  assert.equal((await post("b")).statusCode, 429);
  await queue.flush();
});

test("concurrent SMTP sends are capped and waiting entries still go out", async () => {
  let running = 0;
  let peak = 0;
  const sender = {
    send: async () => {
      peak = Math.max(peak, ++running);
      await new Promise((r) => setTimeout(r, 20));
      running--;
    }
  };
  const queue = new SendQueue(sender as never, undefined, 60_000, { maxConcurrentSends: 2 });
  for (let i = 0; i < 5; i++) queue.enqueue({ id: "a" } as MailAccount, {} as never, 0);
  await queue.flush();
  assert.equal(peak, 2);
  assert.equal(running, 0);
});

test("enqueue response carries the server sendAt", async () => {
  const { post, sendQueue } = await setup();
  const before = Date.now();
  const body = (await post(30)).json();
  assert.equal(Date.parse(body.sendAt) - Date.parse(body.now), 30_000);
  assert.ok(Date.parse(body.now) >= before);
  await sendQueue.flush();
});

test("failed send keeps its draft and error for status polling; cancel reports failed", async () => {
  const sender = { send: async () => { throw new Error("535 auth failed"); } };
  const errors: unknown[] = [];
  const sendQueue = new SendQueue(sender as never, (e) => errors.push(e));
  const accounts = new InMemoryAccountRepository();
  const now = new Date();
  await accounts.addAccount({ id: "account-1", userId: "u", providerId: "naver", emailAddress: "u@example.com",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "x", syncStatus: "idle",
    createdAt: now, updatedAt: now } as MailAccount);
  const app = Fastify();
  await registerRoutes(app, { accounts, sender: sender as never, sendQueue } as never);
  const { id } = (await app.inject({ method: "POST", url: "/mail/send",
    payload: { accountId: "account-1", to: ["a@example.com"], subject: "hi", text: "body", delaySeconds: 0 } })).json();
  await new Promise((r) => setTimeout(r, 30));
  const res = await app.inject({ method: "GET", url: `/mail/send/${id}` });
  assert.equal(res.statusCode, 200);
  const info = res.json();
  assert.equal(info.status, "failed");
  assert.equal(info.error, "535 auth failed");
  assert.equal(info.draft.subject, "hi");
  assert.equal(info.draft.text, "body");
  assert.equal(errors.length, 1);
  const cancel = await app.inject({ method: "POST", url: `/mail/send/${id}/cancel` });
  assert.equal(cancel.statusCode, 409);
  assert.equal(cancel.json().status, "failed");
  assert.equal((await app.inject({ method: "GET", url: "/mail/send/nope" })).statusCode, 404);
});

test("status goes pending, sending, sent and hides the draft on success", async () => {
  let release!: () => void;
  const gate = new Promise<void>((r) => (release = r));
  const queue = new SendQueue({ send: () => gate } as never);
  const { id } = queue.enqueue({} as MailAccount, { subject: "x" } as never, 0.01);
  assert.equal(queue.status(id)?.status, "pending");
  await new Promise((r) => setTimeout(r, 30));
  assert.equal(queue.status(id)?.status, "sending");
  release();
  await queue.flush();
  const info = queue.status(id);
  assert.equal(info?.status, "sent");
  assert.equal(info?.draft, undefined);
});

test("a retry with the same idempotency key returns the first send, not a second one", async () => {
  const sent: string[] = [];
  const sender = { send: async (_a: unknown, draft: { subject: string }) => { sent.push(draft.subject); return { messageId: "<m>", accepted: [] }; } };
  const sendQueue = new SendQueue(sender as never);
  const accounts = new InMemoryAccountRepository();
  const now = new Date();
  await accounts.addAccount({ id: "account-1", userId: "u", providerId: "naver", emailAddress: "u@example.com",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "x", syncStatus: "idle",
    createdAt: now, updatedAt: now } as MailAccount);
  const app = Fastify();
  await registerRoutes(app, { accounts, sender: sender as never, sendQueue } as never);
  const send = (key?: string) => app.inject({ method: "POST", url: "/mail/send",
    payload: { accountId: "account-1", to: ["a@example.com"], subject: "hi", text: "b", delaySeconds: 0,
      ...(key ? { idempotencyKey: key } : {}) } });
  const first = (await send("key-12345678")).json();
  const again = (await send("key-12345678")).json();
  assert.equal(again.id, first.id);
  const other = (await send("key-87654321")).json();
  assert.notEqual(other.id, first.id);
  await new Promise((r) => setTimeout(r, 30));
  assert.deepEqual(sent, ["hi", "hi"]);
});
