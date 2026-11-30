import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import type { IncomingMessageSummary, MailAccount } from "../src/domain/types.js";
import type { ImapReceiver } from "../src/mail/ImapReceiver.js";
import type { Pop3Receiver } from "../src/mail/Pop3Receiver.js";
import type { PushNotifier } from "../src/notifications/PushNotifier.js";
import { registerRoutes } from "../src/api/routes.js";
import {
  MailRulesStore,
  applyRules,
  defaultMailRules,
  effectiveMessage,
  stillAlerts
} from "../src/mail/MailRules.js";
import { NotificationCenter, defaultNotificationSettings } from "../src/notifications/NotificationCenter.js";
import { FollowUpStore } from "../src/workers/FollowUpStore.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { MailSyncWorker } from "../src/workers/MailSyncWorker.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";
import { notifyWokenMessage } from "../src/workers/snoozeWake.js";

const created = new Date(Date.UTC(2026, 0, 1));
const later = new Date(Date.UTC(2026, 0, 2));
const message = (id: string, from: string, extra: Partial<IncomingMessageSummary> = {}): IncomingMessageSummary => ({
  accountId: "a1",
  providerMessageId: id,
  mailbox: "INBOX",
  from,
  subject: `subject ${id}`,
  receivedAt: later,
  arrivedAt: later,
  hasAttachments: false,
  category: "person",
  ...extra
});
const account = (): MailAccount => ({
  id: "a1",
  userId: "demo-user",
  providerId: "naver",
  emailAddress: "me@example.com",
  authMode: "app-password",
  incomingProtocol: "imap",
  encryptedSecretRef: "s",
  createdAt: created,
  updatedAt: created
});

test("screening holds mail from senders never seen before", () => {
  const settings = { ...defaultMailRules, screening: true };
  const fresh = applyRules(settings, message("1", "new@example.com"), false);
  assert.equal(fresh.message.screening, true);
  assert.equal(fresh.notify, false);
  assert.equal(applyRules(settings, message("2", "old@example.com"), true).message.screening, undefined);
  // Decided senders skip screening.
  const allowed = applyRules({ ...settings, senders: { "new@example.com": "allow" } }, message("3", "New <NEW@example.com>"), false);
  assert.equal(allowed.message.screening, undefined);
  assert.equal(allowed.notify, true);
});

test("rules classify, mark read and move; newsletters stay quiet", () => {
  const settings = {
    ...defaultMailRules,
    rules: [
      { id: "r1", field: "subject" as const, contains: "invoice", category: "notification" as const, markRead: true },
      { id: "r2", field: "from" as const, contains: "@news.example", moveTo: "archive" }
    ]
  };
  const invoice = applyRules(settings, message("1", "bill@shop.example", { subject: "Your INVOICE" }), true);
  assert.equal(invoice.message.category, "notification");
  assert.equal(invoice.markRead, true);
  // Mark-read silences the alert only once the worker did it.
  assert.equal(invoice.notify, true);
  assert.equal(applyRules(settings, message("2", "a@news.example"), true).moveTo, "archive");
  assert.equal(applyRules(defaultMailRules, message("3", "x@y", { category: "newsletter" }), true).notify, false);
});

test("later sender decisions change how stored mail shows", () => {
  const settings = { ...defaultMailRules, senders: { "spam@x.example": "block" as const, "boss@x.example": "newsletter" as const } };
  assert.equal(effectiveMessage(settings, message("1", "spam@x.example")), null);
  assert.equal(effectiveMessage(settings, message("2", "boss@x.example", { screening: true }))?.category, "newsletter");
  assert.equal(effectiveMessage(settings, message("2", "boss@x.example", { screening: true }))?.screening, undefined);
});

test("the worker screens, runs rule actions and notifies only what is left", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  await accounts.saveIncomingMessage(message("0", "known@example.com"));
  // Only screening-pending history: the sender is still new.
  await accounts.saveIncomingMessage(message("p", "pending@example.com", { screening: true }));
  // Stored before the newsletter rule existed; a refetch must not reclassify it.
  await accounts.saveIncomingMessage(message("r", "old@shop.example", { category: "notification" }));
  const store = new MailRulesStore(undefined);
  await store.update({
    screening: true,
    rules: [
      { id: "", field: "from", contains: "@ads.example", moveTo: "trash" },
      { id: "", field: "from", contains: "@both.example", markRead: true, moveTo: "archive" },
      { id: "", field: "from", contains: "@shop.example", category: "newsletter" },
      { id: "", field: "subject", contains: "to gone", moveTo: "Gone" },
      { id: "", field: "subject", contains: "read ", markRead: true },
      { id: "", field: "subject", contains: "flag refused", markRead: true, moveTo: "archive" }
    ]
  });
  const notified: string[] = [];
  const moved: Array<[string, string]> = [];
  const seen: string[] = [];
  const worker = new MailSyncWorker(
    accounts,
    {
      fetchLatestBatches: async (_a: MailAccount, _m: string, _l: unknown, onBatch: (items: IncomingMessageSummary[]) => Promise<void>) => {
        await onBatch([
          message("1", "known@example.com"),
          message("2", "stranger@example.com"),
          message("3", "deal@ads.example"),
          message("4", "pending@example.com"),
          message("5", "known@both.example"),
          message("r", "old@shop.example"),
          message("6", "known@example.com", { subject: "to gone" }),
          message("9", "known@example.com", { subject: "read fails" }),
          message("11", "known@example.com", { subject: "read ok" }),
          message("12", "known@example.com", { subject: "flag refused" })
        ]);
        return undefined;
      },
      setFlags: async (_a: MailAccount, _m: string, id: string) => {
        if (id === "9" || id === "12") throw new Error("flag refused");
        seen.push(id);
      }
    } as unknown as ImapReceiver,
    {} as Pop3Receiver,
    { notifyNewMessage: async (_t, item) => { notified.push(item.providerMessageId); } } as PushNotifier,
    {
      mailbox: "INBOX",
      pop3PollIntervalMs: 60_000,
      imapReconnectBaseDelayMs: 1,
      imapReconnectMaxDelayMs: 1,
      backfillYieldMs: 0,
      rules: store,
      // "Gone" is a folder the server does not have.
      moveMessage: async (_account, item, target) => {
        if (target === "Gone") return false;
        moved.push([item.providerMessageId, target]);
        return true;
      }
    }
  );
  // Polled custom-style account so the sync announces new mail.
  const polledAccount = { ...account(), providerId: "custom" as const, lastSyncedAt: created };
  await accounts.updateAccount(polledAccount);
  await worker.syncAccount(polledAccount);
  await worker.stop();
  await new Promise((resolve) => setTimeout(resolve, 10));
  const stored = await accounts.listInbox("demo-user");
  assert.equal(stored.find((item) => item.providerMessageId === "2")?.screening, true);
  assert.equal(stored.find((item) => item.providerMessageId === "4")?.screening, true);
  // A refused read flag does not stop the move of the same rule.
  assert.deepEqual(moved, [["3", "trash"], ["5", "archive"], ["12", "archive"]]);
  assert.deepEqual(seen, ["5", "11"]);
  assert.equal(stored.find((item) => item.providerMessageId === "r")?.category, "notification");
  // Mail a rule could not move or mark read stays unread in INBOX, so it alerts.
  assert.deepEqual(notified, ["1", "6", "9"]);
});

test("routes save rules and sender decisions; blocked mail leaves the list", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  await accounts.saveIncomingMessage(message("1", "spam@x.example"));
  await accounts.saveIncomingMessage(message("2", "friend@x.example", { screening: true }));
  const store = new MailRulesStore(undefined);
  const app = Fastify();
  await registerRoutes(app, { accounts, snoozes: new SnoozeStore(undefined, () => undefined), rules: store } as never);

  const noAction = await app.inject({
    method: "PUT",
    url: "/mail-rules",
    payload: { rules: [{ field: "from", contains: "x" }] }
  });
  assert.notEqual(noAction.statusCode, 200);
  const saved = await app.inject({
    method: "PUT",
    url: "/mail-rules",
    payload: { screening: true, rules: [{ field: "subject", contains: "sale", category: "newsletter" }] }
  });
  assert.equal(saved.json().screening, true);
  assert.ok(saved.json().rules[0].id);

  await app.inject({ method: "PUT", url: "/senders", payload: { address: "spam@x.example", decision: "block" } });
  await app.inject({ method: "PUT", url: "/senders", payload: { address: "Friend@X.example", decision: "allow" } });
  const list = (await app.inject({ url: "/accounts/a1/messages" })).json();
  assert.deepEqual(list.map((item: { id: string; screening?: boolean }) => [item.id, item.screening ?? false]), [["2", false]]);
});

test("an unsubscribe recorded with a display name is keyed by the address applyRules looks up", async () => {
  const store = new MailRulesStore(undefined);
  const settings = await store.unsubscribed("News <News@Shop.example>", true);
  assert.deepEqual(Object.keys(settings.unsubscribed), ["news@shop.example"]);
});

test("a sender decision outranks rules for category and alerts", () => {
  const settings = {
    ...defaultMailRules,
    senders: { "digest@x.example": "newsletter" as const },
    rules: [{ id: "r1", field: "from" as const, contains: "digest", category: "person" as const }]
  };
  const outcome = applyRules(settings, message("1", "digest@x.example"), true);
  assert.equal(outcome.message.category, "newsletter");
  assert.equal(outcome.notify, false);
});

test("search results follow sender decisions", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  const store = new MailRulesStore(undefined);
  await store.decide("spam@x.example", "block");
  await store.decide("digest@x.example", "newsletter");
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    rules: store,
    searchMessages: async () => [
      message("1", "spam@x.example"),
      message("2", "digest@x.example"),
      message("3", "new@x.example"),
      message("4", "shop@x.example")
    ],
    listMailboxes: async () => [{ path: "Archive" }],
    listMailboxMessages: async (_a: MailAccount, mailbox: string) => [
      message("5", "spam@x.example", { mailbox }),
      message("6", "digest@x.example", { mailbox })
    ]
  } as never);
  // Stored copies keep what arrival decided; the IMAP result has neither.
  await accounts.saveIncomingMessage(message("3", "new@x.example", { screening: true }));
  await accounts.saveIncomingMessage(message("4", "shop@x.example", { category: "notification" }));
  const found = (await app.inject({ url: "/accounts/a1/search?q=hi", remoteAddress: "127.0.0.1" })).json();
  assert.deepEqual(
    found.map((item: { id: string; category: string; screening?: boolean }) => [item.id, item.category, item.screening ?? false]),
    [["2", "newsletter", false], ["3", "person", true], ["4", "notification", false]]
  );
  const folder = (await app.inject({ url: "/accounts/a1/mailboxes/messages?mailbox=Archive", remoteAddress: "127.0.0.1" })).json();
  assert.deepEqual(folder.map((item: { id: string; category: string }) => [item.id, item.category]), [["6", "newsletter"]]);
});

test("a woken snooze from a sender blocked meanwhile stays silent", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  await accounts.saveIncomingMessage(message("1", "spam@x.example"));
  await accounts.saveIncomingMessage(message("2", "friend@x.example"));
  const rules = new MailRulesStore(undefined);
  await rules.decide("spam@x.example", "block");
  const pushed: string[] = [];
  const notifications = { notifyOne: async (_u: string, item: IncomingMessageSummary) => { pushed.push(item.providerMessageId); } };
  for (const id of ["1", "2"]) {
    await notifyWokenMessage({ accounts, notifications, rules }, { accountId: "a1", messageKey: id, wakeAt: later.toISOString() });
  }
  assert.deepEqual(pushed, ["2"]);
});

test("screening mail stays out of normal conversations and their counts", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  await accounts.saveIncomingMessage(message("1", "me@x.example", { messageId: "<a@x>" }));
  await accounts.saveIncomingMessage(message("2", "new@x.example", {
    messageId: "<b@x>", inReplyTo: "<a@x>", references: ["<a@x>"], screening: true
  }));
  const app = Fastify();
  await registerRoutes(app, { accounts, snoozes: new SnoozeStore(undefined, () => undefined), rules: new MailRulesStore(undefined) } as never);
  const list = (await app.inject({ url: "/accounts/a1/messages" })).json();
  assert.deepEqual(list.map((item: { id: string; threadCount: number }) => [item.id, item.threadCount]).sort(), [["1", 1], ["2", 2]]);
  const threadId = encodeURIComponent(list[0].threadId);
  const ids = async (query: string) =>
    (await app.inject({ url: `/accounts/a1/threads/${threadId}${query}` })).json().map((item: { id: string }) => item.id);
  assert.deepEqual(await ids(""), ["1"]);
  assert.deepEqual(await ids("?screening=true"), ["1", "2"]);
});

test("mail a rule moved keeps its category and screening in other folders", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  const store = new MailRulesStore(undefined);
  await store.update({
    screening: true,
    rules: [
      { id: "", field: "from", contains: "@shop.example", category: "notification", moveTo: "archive" },
      { id: "", field: "from", contains: "new@", moveTo: "archive" }
    ]
  });
  await store.decide("a@shop.example", "allow");
  const worker = new MailSyncWorker(
    accounts,
    {
      fetchLatestBatches: async (_a: MailAccount, _m: string, _l: unknown, onBatch: (items: IncomingMessageSummary[]) => Promise<void>) => {
        await onBatch([
          message("7", "a@shop.example", { messageId: "<m7@x>" }),
          message("8", "new@x.example", { messageId: "<m8@x>" })
        ]);
        return undefined;
      }
    } as unknown as ImapReceiver,
    {} as Pop3Receiver,
    { notifyNewMessage: async () => undefined } as unknown as PushNotifier,
    {
      mailbox: "INBOX",
      pop3PollIntervalMs: 60_000,
      imapReconnectBaseDelayMs: 1,
      imapReconnectMaxDelayMs: 1,
      backfillYieldMs: 0,
      rules: store,
      moveMessage: async () => true
    }
  );
  const polledAccount = { ...account(), providerId: "custom" as const, lastSyncedAt: created };
  await accounts.updateAccount(polledAccount);
  await worker.syncAccount(polledAccount);
  await worker.stop();
  // Like server.ts: the stored copy goes once the server moved it.
  for (const id of ["7", "8"]) await accounts.deleteMessage("a1", id);

  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    rules: store,
    listMailboxes: async () => [{ path: "Archive" }],
    // The destination reports new UIDs and a header-only category.
    listMailboxMessages: async (_a: MailAccount, mailbox: string) => [
      message("70", "a@shop.example", { mailbox, messageId: "<m7@x>" }),
      message("80", "new@x.example", { mailbox, messageId: "<m8@x>" })
    ],
    stopAccountSync: async () => undefined
  } as never);
  const folder = (await app.inject({ url: "/accounts/a1/mailboxes/messages?mailbox=Archive", remoteAddress: "127.0.0.1" })).json();
  assert.deepEqual(
    folder.map((item: { id: string; category: string; screening?: boolean }) => [item.id, item.category, item.screening ?? false]),
    [["70", "notification", false], ["80", "person", true]]
  );
  await app.inject({ method: "DELETE", url: "/accounts/a1" });
  assert.equal(store.movedState("a1", "<m7@x>"), undefined);
});

test("the moved-mail record is bounded", async () => {
  const store = new MailRulesStore(undefined);
  for (let i = 0; i <= 1000; i++) await store.rememberMoved("a1", message(String(i), "x@y", { messageId: `<${i}@x>` }));
  assert.equal(store.movedState("a1", "<0@x>"), undefined);
  assert.equal(store.movedState("a1", "<1000@x>")?.category, "person");
});

test("a sender stays known after its mail is archived or deleted", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  const store = new MailRulesStore(undefined);
  let batch = [message("1", "friend@x.example")];
  const notified: string[] = [];
  const worker = new MailSyncWorker(
    accounts,
    {
      fetchLatestBatches: async (_a: MailAccount, _m: string, _l: unknown, onBatch: (items: IncomingMessageSummary[]) => Promise<void>) => {
        await onBatch(batch);
        return undefined;
      }
    } as unknown as ImapReceiver,
    {} as Pop3Receiver,
    { notifyNewMessage: async (_t, item) => { notified.push(item.providerMessageId); } } as PushNotifier,
    { mailbox: "INBOX", pop3PollIntervalMs: 60_000, imapReconnectBaseDelayMs: 1, imapReconnectMaxDelayMs: 1, backfillYieldMs: 0, rules: store }
  );
  const polledAccount = { ...account(), providerId: "custom" as const, lastSyncedAt: created };
  await accounts.updateAccount(polledAccount);
  await worker.syncAccount(polledAccount);
  await accounts.deleteMessage("a1", "1");
  await store.update({ screening: true });
  batch = [message("2", "friend@x.example"), message("3", "stranger@x.example")];
  await worker.syncAccount(polledAccount);
  await worker.stop();
  await new Promise((resolve) => setTimeout(resolve, 10));
  const stored = await accounts.listInbox("demo-user");
  assert.equal(stored.find((item) => item.providerMessageId === "2")?.screening, undefined);
  assert.equal(stored.find((item) => item.providerMessageId === "3")?.screening, true);
  assert.deepEqual(notified, ["1", "2"]);
  await store.removeAccount("a1");
  assert.equal(store.isKnownSender("a1", "friend@x.example"), false);
});

test("mail the user moved keeps its category and screening in the destination", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  await accounts.saveIncomingMessage(message("1", "new@x.example", { messageId: "<m1@x>", category: "notification", screening: true }));
  const store = new MailRulesStore(undefined);
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    rules: store,
    listMailboxes: async () => [{ path: "INBOX" }, { path: "Archive", role: "archive" }],
    moveMessage: async () => undefined,
    listMailboxMessages: async (_a: MailAccount, mailbox: string) => [
      message("10", "new@x.example", { mailbox, messageId: "<m1@x>" })
    ]
  } as never);
  const moved = await app.inject({ method: "POST", url: "/accounts/a1/messages/1/move", payload: { action: "archive" } });
  assert.equal(moved.statusCode, 200);
  const folder = (await app.inject({ url: "/accounts/a1/mailboxes/messages?mailbox=Archive", remoteAddress: "127.0.0.1" })).json();
  assert.deepEqual(
    folder.map((item: { id: string; category: string; screening?: boolean }) => [item.id, item.category, item.screening ?? false]),
    [["10", "notification", true]]
  );
});

test("mail moved back to INBOX gets its category and screening again", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  const store = new MailRulesStore(undefined);
  await store.rememberMoved("a1", message("1", "new@x.example", { messageId: "<m1@x>", category: "notification", screening: true }));
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    rules: store,
    listMailboxes: async () => [{ path: "INBOX" }, { path: "Archive", role: "archive" }],
    moveMessage: async () => "42",
    // A fresh header-only summary, as IMAP gives it.
    fetchMessageSummary: async (_a: MailAccount, id: string, mailbox: string) =>
      message(id, "new@x.example", { mailbox, messageId: "<m1@x>" })
  } as never);
  const restored = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/10/move?mailbox=Archive",
    payload: { action: "move", destination: "INBOX" },
    remoteAddress: "127.0.0.1"
  });
  assert.equal(restored.statusCode, 200);
  const stored = (await accounts.listInbox("demo-user")).find((item) => item.providerMessageId === "42");
  assert.equal(stored?.category, "notification");
  assert.equal(stored?.screening, true);
});

test("screened and muted mail skips the notification center but still ends follow-ups", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  const store = new MailRulesStore(undefined);
  await store.update({ screening: true });
  await store.decide("known@example.com", "allow");
  const centered: string[] = [];
  const stored: string[] = [];
  const worker = new MailSyncWorker(
    accounts,
    {
      fetchLatestBatches: async (_a: MailAccount, _m: string, _l: unknown, onBatch: (items: IncomingMessageSummary[]) => Promise<void>) => {
        await onBatch([
          message("1", "known@example.com"),
          message("2", "stranger@example.com", { inReplyTo: "<sent@x>" }),
          message("3", "known@example.com", { category: "newsletter" })
        ]);
        return undefined;
      }
    } as unknown as ImapReceiver,
    {} as Pop3Receiver,
    { notifyNewMessage: async () => undefined } as unknown as PushNotifier,
    {
      mailbox: "INBOX",
      pop3PollIntervalMs: 60_000,
      imapReconnectBaseDelayMs: 1,
      imapReconnectMaxDelayMs: 1,
      backfillYieldMs: 0,
      rules: store,
      onStored: (item) => { stored.push(item.providerMessageId); },
      notifications: { incoming: async (_a: MailAccount, item: IncomingMessageSummary) => { centered.push(item.providerMessageId); } } as never
    }
  );
  const polledAccount = { ...account(), providerId: "custom" as const, lastSyncedAt: created };
  await accounts.updateAccount(polledAccount);
  await worker.syncAccount(polledAccount);
  await worker.stop();
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.deepEqual(centered, ["1"]);
  assert.deepEqual(stored.sort(), ["1", "2", "3"]);
});

function waitingCenter(rules: MailRulesStore, now: () => Date) {
  const sent: string[] = [];
  const push = {
    notifyNewMessage: async (_t: unknown, item: IncomingMessageSummary) => { sent.push(item.providerMessageId); },
    notifySummary: async (_t: unknown, summary: { count: number }) => { sent.push(`summary:${summary.count}`); }
  } as unknown as PushNotifier;
  const center = new NotificationCenter(push, async () => [], async () => account(), {
    groupDelayMs: 10,
    quietCheckMs: 5,
    now,
    stillAlerts: (item) => stillAlerts(rules.get(), item)
  });
  return { center, sent };
}

test("a sender blocked while its grouped alert waits stays silent", async () => {
  const rules = new MailRulesStore(undefined);
  const { center, sent } = waitingCenter(rules, () => new Date(Date.UTC(2026, 10, 30, 3)));
  await center.incoming(account(), message("1", "spam@x.example"));
  await center.incoming(account(), message("2", "friend@x.example"));
  await rules.decide("spam@x.example", "block");
  await new Promise((resolve) => setTimeout(resolve, 30));
  center.stop();
  assert.deepEqual(sent, ["2"]);
});

test("mail held for quiet hours leaves out senders blocked or muted meanwhile", async () => {
  const rules = new MailRulesStore(undefined);
  // 23:30 in Seoul, then 07:05.
  let now = new Date(Date.UTC(2026, 10, 30, 14, 30));
  const { center, sent } = waitingCenter(rules, () => now);
  await center.updateSettings({
    ...defaultNotificationSettings,
    quietHours: { start: "23:00", end: "07:00", timeZone: "Asia/Seoul", weekends: false }
  });
  await center.incoming(account(), message("1", "spam@x.example"));
  await center.incoming(account(), message("2", "friend@x.example"));
  await center.incoming(account(), message("3", "letters@x.example"));
  await rules.decide("spam@x.example", "block");
  await rules.decide("letters@x.example", "newsletter");
  now = new Date(Date.UTC(2026, 10, 30, 22, 5));
  await new Promise((resolve) => setTimeout(resolve, 30));
  center.stop();
  assert.deepEqual(sent, ["summary:1"]);
});

test("reply later hides mail from blocked senders like other lists", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  await accounts.saveIncomingMessage(message("1", "spam@x.example"));
  await accounts.saveIncomingMessage(message("2", "friend@x.example"));
  const rules = new MailRulesStore(undefined);
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    followUps: new FollowUpStore(undefined, async () => undefined),
    rules
  } as never);
  for (const id of ["1", "2"]) {
    assert.equal((await app.inject({ method: "POST", url: `/accounts/a1/messages/${id}/reply-later` })).statusCode, 204);
  }
  await rules.decide("spam@x.example", "block");
  const listed = (await app.inject({ url: "/reply-later" })).json();
  assert.deepEqual(listed.map((item: { id: string }) => item.id), ["2"]);
});
