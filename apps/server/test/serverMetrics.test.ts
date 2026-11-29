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
  metrics.pushNotifications = 3;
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
  assert.equal(body.pushNotifications, 3);
  assert.ok(body.memory.rssBytes > 0);
  // Counts only: nothing about the accounts themselves.
  assert.doesNotMatch(response.body, /u@example\.test|secret-value/);

  const remote = await app.inject({ url: "/metrics", remoteAddress: "203.0.113.5" });
  assert.equal(remote.statusCode, 403);
});
