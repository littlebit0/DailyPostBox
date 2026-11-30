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
  let syncs = 0;
  const syncCount = () => syncs;
  const syncWorker = worker(accounts, {
    // The sync's login measures CAPABILITY.
    fetchLatestBatches: async (target: MailAccount) => {
      syncs += 1;
      // Measured only from the second sync on, so the account starts polled.
      if (syncs >= 2) target.incomingCapabilities = capabilities(true);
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
    // ...and catches up once after the watcher started.
    await new Promise((resolve) => setTimeout(resolve, 20));
    assert.equal(syncCount(), 3);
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

test("IDLE found by the first sync starts a watcher, not a polling timer", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = customAccount();
  await accounts.addAccount(account);
  let watches = 0;
  let syncs = 0;
  const syncWorker = worker(accounts, {
    fetchLatestBatches: async (target: MailAccount) => {
      syncs += 1;
      target.incomingCapabilities = capabilities(true);
      return undefined;
    },
    watch: async () => {
      watches += 1;
      return async () => undefined;
    }
  }, 10);
  try {
    await syncWorker.startAccount(account);
    assert.equal(watches, 1);
    // One catch-up sync after the watcher, for mail that came in between.
    assert.equal(syncs, 2);
    const before = syncs;
    await new Promise((resolve) => setTimeout(resolve, 40));
    // No 10 ms polling timer was installed.
    assert.equal(syncs, before);
  } finally {
    await syncWorker.stop();
  }
});

test("an account stopped during a watch-to-poll switch gets no polling timer", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = { ...customAccount(), providerId: "naver" as const, connectionOverride: undefined };
  await accounts.addAccount(account);
  let releaseLogout: () => void = () => undefined;
  let syncs = 0;
  const syncWorker = worker(accounts, {
    fetchLatestBatches: async () => {
      syncs += 1;
      return undefined;
    },
    watch: async (target: MailAccount) => {
      target.incomingCapabilities = capabilities(false);
      return () => new Promise<void>((resolve) => {
        releaseLogout = resolve;
      });
    }
  }, 10);
  try {
    void syncWorker.startAccount(account);
    await new Promise((resolve) => setTimeout(resolve, 10));
    await syncWorker.stopAccount(account.id);
    releaseLogout();
    await new Promise((resolve) => setTimeout(resolve, 10));
    const after = syncs;
    await new Promise((resolve) => setTimeout(resolve, 40));
    assert.equal(syncs, after);
  } finally {
    await syncWorker.stop();
  }
});

test("dropping the polling timer keeps an already running watcher", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = customAccount();
  await accounts.addAccount(account);
  let watches = 0;
  let measured = false;
  const syncWorker = worker(accounts, {
    fetchLatestBatches: async (target: MailAccount) => {
      if (measured) target.incomingCapabilities = capabilities(true);
      return undefined;
    },
    watch: async () => {
      watches += 1;
      return async () => undefined;
    }
  });
  try {
    await syncWorker.startAccount(account); // polled: no IDLE known yet
    measured = true;
    account.incomingCapabilities = capabilities(true);
    // A re-validation resumes the account: a watcher starts beside the timer.
    await syncWorker.startAccount(account);
    await syncWorker.syncAccount(account);
    assert.equal(watches, 1);
  } finally {
    await syncWorker.stop();
  }
});

test("mail found by the catch-up sync after switching to watching is announced", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = customAccount();
  await accounts.addAccount(account);
  const notified: string[] = [];
  let syncs = 0;
  const syncWorker = new MailSyncWorker(accounts, {
    fetchLatestBatches: async (
      target: MailAccount,
      _mailbox: string,
      _limit: unknown,
      onBatch: (items: unknown[]) => Promise<void>
    ) => {
      syncs += 1;
      if (syncs >= 2) target.incomingCapabilities = capabilities(true);
      // Arrived between the switching sync and the watcher.
      if (syncs === 3) {
        await onBatch([{
          accountId: account.id, providerMessageId: "51", mailbox: "INBOX",
          from: "a@example.com", subject: "in between", receivedAt: new Date(),
          arrivedAt: new Date(Date.now() + 1000), hasAttachments: false
        }]);
      }
      return undefined;
    },
    watch: async () => async () => undefined
  } as unknown as ImapReceiver, {} as Pop3Receiver, {
    notifyNewMessage: async (_targets, message) => {
      notified.push(message.providerMessageId);
    }
  } as PushNotifier, {
    mailbox: "INBOX",
    pop3PollIntervalMs: 60_000,
    imapReconnectBaseDelayMs: 1,
    imapReconnectMaxDelayMs: 1,
    backfillYieldMs: 0
  });
  try {
    await syncWorker.startAccount(account);
    await syncWorker.syncAccount(account);
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(syncs, 3);
    assert.deepEqual(notified, ["51"]);
  } finally {
    await syncWorker.stop();
  }
});

test("re-validation that finds IDLE on a polled account announces mail from its catch-up sync", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = customAccount();
  await accounts.addAccount(account);
  const notified: string[] = [];
  let syncs = 0;
  let watches = 0;
  const syncWorker = new MailSyncWorker(accounts, {
    fetchLatestBatches: async (
      _target: MailAccount,
      _mailbox: string,
      _limit: unknown,
      onBatch: (items: unknown[]) => Promise<void>
    ) => {
      syncs += 1;
      // Arrived after the last poll, before the watcher opened the mailbox.
      if (syncs === 2) {
        await onBatch([{
          accountId: account.id, providerMessageId: "61", mailbox: "INBOX",
          from: "a@example.com", subject: "since last poll", receivedAt: new Date(),
          arrivedAt: new Date(Date.now() + 1000), hasAttachments: false
        }]);
      }
      return undefined;
    },
    watch: async () => {
      watches += 1;
      return async () => undefined;
    }
  } as unknown as ImapReceiver, {} as Pop3Receiver, {
    notifyNewMessage: async (_targets, message) => {
      notified.push(message.providerMessageId);
    }
  } as PushNotifier, {
    mailbox: "INBOX",
    pop3PollIntervalMs: 60_000,
    imapReconnectBaseDelayMs: 1,
    imapReconnectMaxDelayMs: 1,
    backfillYieldMs: 0
  });
  try {
    await syncWorker.startAccount(account);
    // Re-validation measured IDLE and resumes the account.
    account.incomingCapabilities = capabilities(true);
    await syncWorker.resumeAccount(account);
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(watches, 1);
    assert.equal(syncs, 2);
    assert.deepEqual(notified, ["61"]);
  } finally {
    await syncWorker.stop();
  }
});

test("re-validation during a running poll syncs again after the watcher starts", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = customAccount();
  await accounts.addAccount(account);
  const notified: string[] = [];
  let syncs = 0;
  let watches = 0;
  let releasePoll: () => void = () => undefined;
  const syncWorker = new MailSyncWorker(accounts, {
    fetchLatestBatches: async (
      _target: MailAccount,
      _mailbox: string,
      _limit: unknown,
      onBatch: (items: unknown[]) => Promise<void>
    ) => {
      syncs += 1;
      // The second sync is a poll whose UID snapshot predates the watcher.
      if (syncs === 2) await new Promise<void>((resolve) => { releasePoll = resolve; });
      // Arrived after that snapshot, before the watcher opened the mailbox.
      if (syncs === 3) {
        await onBatch([{
          accountId: account.id, providerMessageId: "71", mailbox: "INBOX",
          from: "a@example.com", subject: "during the poll", receivedAt: new Date(),
          arrivedAt: new Date(Date.now() + 1000), hasAttachments: false
        }]);
      }
      return undefined;
    },
    watch: async () => {
      watches += 1;
      return async () => undefined;
    }
  } as unknown as ImapReceiver, {} as Pop3Receiver, {
    notifyNewMessage: async (_targets, message) => {
      notified.push(message.providerMessageId);
    }
  } as PushNotifier, {
    mailbox: "INBOX",
    pop3PollIntervalMs: 60_000,
    imapReconnectBaseDelayMs: 1,
    imapReconnectMaxDelayMs: 1,
    backfillYieldMs: 0
  });
  try {
    await syncWorker.startAccount(account);
    const poll = syncWorker.syncAccount(account);
    await new Promise((resolve) => setTimeout(resolve, 5));
    account.incomingCapabilities = capabilities(true);
    const resumed = syncWorker.resumeAccount(account);
    await new Promise((resolve) => setTimeout(resolve, 5));
    releasePoll();
    await poll;
    await resumed;
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.equal(watches, 1);
    assert.equal(syncs, 3);
    assert.deepEqual(notified, ["71"]);
    assert.equal((await accounts.listInbox("demo-user")).some((m) => m.providerMessageId === "71"), true);
  } finally {
    await syncWorker.stop();
  }
});

test("a poll that runs while the re-validated watcher connects still announces", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = customAccount();
  await accounts.addAccount(account);
  const notified: string[] = [];
  let syncs = 0;
  let releaseWatch: () => void = () => undefined;
  const syncWorker = new MailSyncWorker(accounts, {
    fetchLatestBatches: async (
      _target: MailAccount,
      _mailbox: string,
      _limit: unknown,
      onBatch: (items: unknown[]) => Promise<void>
    ) => {
      syncs += 1;
      // The poll that runs while the watcher is still connecting finds new mail.
      if (syncs === 2) {
        await onBatch([{
          accountId: account.id, providerMessageId: "81", mailbox: "INBOX",
          from: "a@example.com", subject: "while connecting", receivedAt: new Date(),
          arrivedAt: new Date(Date.now() + 1000), hasAttachments: false
        }]);
      }
      return undefined;
    },
    watch: async () => {
      await new Promise<void>((resolve) => { releaseWatch = resolve; });
      return async () => undefined;
    }
  } as unknown as ImapReceiver, {} as Pop3Receiver, {
    notifyNewMessage: async (_targets, message) => {
      notified.push(message.providerMessageId);
    }
  } as PushNotifier, {
    mailbox: "INBOX",
    pop3PollIntervalMs: 60_000,
    imapReconnectBaseDelayMs: 1,
    imapReconnectMaxDelayMs: 1,
    backfillYieldMs: 0
  });
  try {
    await syncWorker.startAccount(account);
    account.incomingCapabilities = capabilities(true);
    const resumed = syncWorker.resumeAccount(account);
    await new Promise((resolve) => setTimeout(resolve, 5));
    // The old polling timer fires while the watcher connects.
    await syncWorker.syncAccount(account);
    releaseWatch();
    await resumed;
    await new Promise((resolve) => setTimeout(resolve, 30));
    assert.deepEqual(notified, ["81"]);
  } finally {
    await syncWorker.stop();
  }
});
