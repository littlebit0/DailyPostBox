import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import { registerRoutes } from "../src/api/routes.js";
import { ServerMetrics } from "../src/metrics/ServerMetrics.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";

test("metrics report counts and memory to this device only", async () => {
  const now = new Date();
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "u@example.test",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "secret-value",
    syncStatus: "idle", createdAt: now, updatedAt: now
  });
  const metrics = new ServerMetrics();
  metrics.imapConnects = 2;
  metrics.imapReconnects = 1;
  metrics.newMailNotifications = 3;
  metrics.pushDeliveries = 5;
  const app = Fastify();
  await registerRoutes(app, {
    accounts, metrics, syncActivity: () => ({ watching: 1, polling: 0 }),
    sender: {} as never, snoozes: {} as never,
    validateAccount: async () => undefined,
    fetchMessageContent: async () => { throw new Error("unused"); },
    startAccountSync: async () => undefined,
    resumeAccountSync: async () => undefined,
    stopAccountSync: async () => undefined
  } as never);

  const response = await app.inject("/metrics");
  assert.equal(response.statusCode, 200);
  const body = response.json();
  assert.equal(body.accounts, 1);
  assert.deepEqual(body.imap, { watching: 1, polling: 0, connects: 2, reconnects: 1 });
  assert.equal(body.newMailNotifications, 3);
  assert.equal(body.pushDeliveries, 5);
  assert.ok(body.memory.rssBytes > 0);
  // Counts only: nothing about the accounts themselves.
  assert.doesNotMatch(response.body, /u@example\.test|secret-value/);

  const remote = await app.inject({ url: "/metrics", remoteAddress: "203.0.113.5" });
  assert.equal(remote.statusCode, 403);
});

test("watching counts only connected watchers, not ones waiting to reconnect", async () => {
  const { MailSyncWorker } = await import("../src/workers/MailSyncWorker.js");
  const repository = new InMemoryAccountRepository();
  const now = new Date();
  const account = {
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "u@example.test",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "x",
    lastSyncedAt: now, createdAt: now, updatedAt: now
  } as never;
  await repository.addAccount(account);
  let fail: ((error: Error) => void) | undefined;
  let watches = 0;
  const imap = {
    watch: async (_a: unknown, _m: string, _on: unknown, onError: (error: Error) => void) => {
      watches += 1;
      if (watches > 1) throw new Error("still down");
      fail = onError;
      return async () => undefined;
    },
    fetchLatestBatches: async () => ({ messages: [], uidValidity: "1", highestUid: 0 })
  };
  const worker = new MailSyncWorker(repository, imap as never, {} as never, {} as never, {
    mailbox: "INBOX", pop3PollIntervalMs: 60_000, imapReconnectBaseDelayMs: 10_000,
    imapReconnectMaxDelayMs: 10_000, backfillYieldMs: 0, metrics: new ServerMetrics()
  });
  try {
    await worker.startAccount(account);
    assert.equal(worker.activity().watching, 1);
    fail?.(new Error("connection lost"));
    // Waiting out the reconnect delay: not a live connection.
    assert.equal(worker.activity().watching, 0);
  } finally {
    await worker.stop();
  }
  assert.equal(worker.activity().watching, 0);
});
