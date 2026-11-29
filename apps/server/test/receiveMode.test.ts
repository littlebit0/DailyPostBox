import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import type { MailAccount } from "../src/domain/types.js";
import type { ImapReceiver } from "../src/mail/ImapReceiver.js";
import type { Pop3Receiver } from "../src/mail/Pop3Receiver.js";
import type { PushNotifier } from "../src/notifications/PushNotifier.js";
import { registerRoutes } from "../src/api/routes.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { MailSyncWorker } from "../src/workers/MailSyncWorker.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";

const capabilities = (idle: boolean) => ({
  idle,
  move: true,
  specialUse: true,
  condstore: false,
  checkedAt: new Date(0).toISOString()
});

function customAccount(): MailAccount {
  const now = new Date();
  return {
    id: "custom-account",
    userId: "demo-user",
    providerId: "custom",
    emailAddress: "me@example.com",
    authMode: "app-password",
    incomingProtocol: "imap",
    encryptedSecretRef: "secret",
    lastSyncedAt: now,
    // No supportsIdle: the custom entry guesses "no IDLE".
    connectionOverride: { incoming: { host: "imap.example.com", port: 993, secure: true } },
    createdAt: now,
    updatedAt: now
  };
}

function worker(accounts: InMemoryAccountRepository, imap: object, pollMs = 60_000) {
  return new MailSyncWorker(accounts, imap as ImapReceiver, {} as Pop3Receiver, {} as PushNotifier, {
    mailbox: "INBOX",
    pop3PollIntervalMs: pollMs,
    imapReconnectBaseDelayMs: 1,
    imapReconnectMaxDelayMs: 1,
    backfillYieldMs: 0
  });
}

test("a polled server that reports IDLE at login is watched from then on", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = customAccount();
  await accounts.addAccount(account);
  let watches = 0;
  const syncWorker = worker(accounts, {
    // The sync's login measures CAPABILITY.
    fetchLatestBatches: async (target: MailAccount) => {
      target.incomingCapabilities = capabilities(true);
      return undefined;
    },
    watch: async () => {
      watches += 1;
      return async () => undefined;
    }
  });
  try {
    await syncWorker.startAccount(account);
    // First sync ran before polling started; the next one switches.
    await syncWorker.syncAccount(account);
    assert.equal(watches, 1);
  } finally {
    await syncWorker.stop();
  }
});

test("a watched server that turns out to have no IDLE is polled instead", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = { ...customAccount(), providerId: "naver" as const, connectionOverride: undefined };
  await accounts.addAccount(account);
  let stopped = 0;
  let syncs = 0;
  const syncWorker = worker(accounts, {
    fetchLatestBatches: async () => {
      syncs += 1;
      return undefined;
    },
    watch: async (target: MailAccount) => {
      target.incomingCapabilities = capabilities(false);
      return async () => {
        stopped += 1;
      };
    }
  }, 20);
  try {
    await syncWorker.startAccount(account);
    await new Promise((resolve) => setTimeout(resolve, 70));
    assert.equal(stopped, 1);
    // The 20 ms polling timer now drives the syncs.
    assert.ok(syncs >= 2, `expected polling syncs, got ${syncs}`);
  } finally {
    await syncWorker.stop();
  }
});

test("the poll interval can be set to 1, 5 or 15 minutes", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(customAccount());
  const updated: Array<number | undefined> = [];
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    updatePolling: async (account: MailAccount) => {
      updated.push(account.pollIntervalMinutes);
    }
  } as never);
  const ok = await app.inject({
    method: "PATCH",
    url: "/accounts/custom-account/polling",
    payload: { minutes: 5 }
  });
  assert.equal(ok.statusCode, 200);
  assert.equal(ok.json().pollIntervalMinutes, 5);
  assert.deepEqual(updated, [5]);
  const bad = await app.inject({
    method: "PATCH",
    url: "/accounts/custom-account/polling",
    payload: { minutes: 3 }
  });
  assert.notEqual(bad.statusCode, 200);
  const list = await app.inject({ url: "/accounts" });
  assert.equal(list.json()[0].receiveMode, "poll");
});
