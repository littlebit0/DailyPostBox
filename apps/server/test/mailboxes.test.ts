import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import type { IncomingMessageSummary, MailAccount, MessageFlagChange } from "../src/domain/types.js";
import type { ImapReceiver } from "../src/mail/ImapReceiver.js";
import type { Pop3Receiver } from "../src/mail/Pop3Receiver.js";
import type { PushNotifier } from "../src/notifications/PushNotifier.js";
import { registerRoutes } from "../src/api/routes.js";
import {
  applyRoleOverrides,
  guessRoleFromName,
  targetMailbox,
  toMailboxInfo,
  type MailboxInfo
} from "../src/mail/mailboxes.js";
import {
  InMemoryAccountRepository,
  type MessageChanges
} from "../src/workers/AccountRepository.js";
import { MailSyncWorker } from "../src/workers/MailSyncWorker.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";

test("maps SPECIAL-USE flags and skips folders that cannot be opened", () => {
  const mailboxes = toMailboxInfo([
    { path: "INBOX", name: "INBOX", specialUse: "\\Inbox", specialUseSource: "name" },
    { path: "[Gmail]", name: "[Gmail]", flags: new Set(["\\Noselect"]) },
    { path: "[Gmail]/All Mail", name: "All Mail", specialUse: "\\All", specialUseSource: "extension" },
    { path: "[Gmail]/Trash", name: "Trash", specialUse: "\\Trash", specialUseSource: "extension" },
    { path: "Projects", name: "Projects" }
  ]);
  assert.deepEqual(mailboxes.map((item) => [item.path, item.role, item.roleSource]), [
    ["INBOX", "inbox", "name"],
    ["[Gmail]/All Mail", "all", "server"],
    ["[Gmail]/Trash", "trash", "server"],
    ["Projects", null, undefined]
  ]);
  // Gmail has no \Archive: archiving moves to All Mail, which drops the Inbox label.
  assert.equal(targetMailbox(mailboxes, "archive")?.path, "[Gmail]/All Mail");
  assert.equal(targetMailbox(mailboxes, "trash")?.path, "[Gmail]/Trash");
});

test("guesses Korean folder names only for roles nobody else has", () => {
  assert.equal(guessRoleFromName("스팸메일함"), "junk");
  assert.equal(guessRoleFromName("보낸 메일함"), "sent");
  assert.equal(guessRoleFromName("Project"), null);
  const mailboxes = toMailboxInfo([
    { path: "Trash", name: "Trash", specialUse: "\\Trash", specialUseSource: "extension" },
    { path: "휴지통", name: "휴지통" },
    { path: "스팸메일함", name: "스팸메일함" }
  ]);
  assert.deepEqual(mailboxes.map((item) => item.role), ["trash", null, "junk"]);
  // No archive folder at all: archiving has nowhere to go.
  assert.equal(targetMailbox(mailboxes, "archive"), undefined);
});

test("user overrides replace the guessed folder for a role", () => {
  const mailboxes: MailboxInfo[] = [
    { path: "INBOX", name: "INBOX", role: "inbox" },
    { path: "Deleted", name: "Deleted", role: "trash", roleSource: "name" },
    { path: "Bin", name: "Bin", role: null }
  ];
  const overridden = applyRoleOverrides(mailboxes, { trash: "Bin" });
  assert.deepEqual(overridden.map((item) => item.role), ["inbox", null, "trash"]);
  assert.equal(targetMailbox(overridden, "trash")?.path, "Bin");
});

const now = new Date();
const mailAccount = (): MailAccount => ({
  id: "account-1",
  userId: "demo-user",
  providerId: "naver",
  emailAddress: "user@example.com",
  authMode: "app-password",
  incomingProtocol: "imap",
  encryptedSecretRef: "secret",
  createdAt: now,
  updatedAt: now
});
const message = (id: string, mailbox = "INBOX", extra: Partial<IncomingMessageSummary> = {}) => ({
  accountId: "account-1",
  providerMessageId: id,
  mailbox,
  from: "a@example.com",
  subject: `subject ${mailbox} ${id}`,
  receivedAt: now,
  hasAttachments: false,
  seen: false,
  flagged: false,
  ...extra
});

async function setup(serverMailboxes: MailboxInfo[]) {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(mailAccount());
  await accounts.saveIncomingMessage(message("7"));
  const snoozes = new SnoozeStore(undefined, () => undefined);
  const moves: Array<[string, string, string]> = [];
  const deletes: Array<[string, string]> = [];
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes,
    sender: {} as never,
    validateAccount: async () => undefined,
    fetchMessageContent: async (_account, item) => ({
      text: `body of ${item.mailbox} ${item.providerMessageId}`,
      attachments: [],
      links: []
    }) as never,
    setMessageFlags: async () => undefined,
    fetchMessageSummary: async (_account, id, mailbox) =>
      mailbox === "Trash" && id === "7" ? message("7", "Trash") : null,
    listMailboxes: async () => serverMailboxes,
    listMailboxMessages: async (_account, mailbox) => [message("3", mailbox)],
    moveMessage: async (_account, item, destination) => {
      moves.push([item.mailbox, item.providerMessageId, destination]);
    },
    deleteMessage: async (_account, item) => {
      deletes.push([item.mailbox, item.providerMessageId]);
    },
    startAccountSync: async () => undefined,
    resumeAccountSync: async () => undefined,
    stopAccountSync: async () => undefined
  } as never);
  return { app, accounts, snoozes, moves, deletes };
}

const naverMailboxes: MailboxInfo[] = [
  { path: "INBOX", name: "INBOX", role: "inbox" },
  { path: "Sent Messages", name: "Sent Messages", role: "sent", roleSource: "server" },
  { path: "Trash", name: "Trash", role: "trash", roleSource: "server" },
  { path: "Archive", name: "Archive", role: "archive", roleSource: "server" },
  { path: "Work", name: "Work", role: null }
];

test("archive moves on the server first, then drops the stored copy", async () => {
  const { app, accounts, moves } = await setup(naverMailboxes);
  const response = await app.inject({
    method: "POST",
    url: "/accounts/account-1/messages/7/move",
    payload: { action: "archive" }
  });
  assert.equal(response.statusCode, 200);
  assert.deepEqual(response.json(), { mailbox: "Archive" });
  assert.deepEqual(moves, [["INBOX", "7", "Archive"]]);
  assert.equal((await accounts.listInbox("demo-user")).length, 0);
});

test("a missing archive folder or unknown destination moves nothing", async () => {
  const { app, accounts, moves } = await setup(naverMailboxes.filter((item) => item.role !== "archive"));
  const archive = await app.inject({
    method: "POST",
    url: "/accounts/account-1/messages/7/move",
    payload: { action: "archive" }
  });
  assert.equal(archive.statusCode, 409);
  assert.equal(archive.json().code, "no_mailbox");
  const unknown = await app.inject({
    method: "POST",
    url: "/accounts/account-1/messages/7/move",
    payload: { action: "move", destination: "Nope" }
  });
  assert.equal(unknown.statusCode, 409);
  assert.deepEqual(moves, []);
  assert.equal((await accounts.listInbox("demo-user")).length, 1);
});

test("permanent delete is refused outside the trash", async () => {
  const { app, accounts, deletes } = await setup(naverMailboxes);
  const response = await app.inject({
    method: "POST",
    url: "/accounts/account-1/messages/7/move",
    payload: { action: "delete" }
  });
  assert.equal(response.statusCode, 400);
  assert.equal(response.json().code, "not_in_trash");
  assert.deepEqual(deletes, []);
  assert.equal((await accounts.listInbox("demo-user")).length, 1);
});

test("a message in the trash can be deleted, and keeps the INBOX copy with the same UID", async () => {
  const { app, accounts, deletes } = await setup(naverMailboxes);
  const response = await app.inject({
    method: "POST",
    url: "/accounts/account-1/messages/7/move?mailbox=Trash",
    payload: { action: "delete" }
  });
  assert.equal(response.statusCode, 200);
  assert.deepEqual(deletes, [["Trash", "7"]]);
  // UIDs repeat across folders; the stored INBOX message 7 is another mail.
  assert.equal((await accounts.listInbox("demo-user")).length, 1);
});

test("another mailbox's message is read from that mailbox, not the stored INBOX copy", async () => {
  const { app } = await setup(naverMailboxes);
  const detail = await app.inject({ url: "/accounts/account-1/messages/7?mailbox=Trash" });
  assert.equal(detail.statusCode, 200);
  assert.equal(detail.json().mailbox, "Trash");
  assert.equal(detail.json().body, "body of Trash 7");
  const list = await app.inject({ url: "/accounts/account-1/mailboxes/messages?mailbox=Work" });
  assert.equal(list.statusCode, 200);
  assert.deepEqual(list.json().map((item: { mailbox: string }) => item.mailbox), ["Work"]);
  const missing = await app.inject({ url: "/accounts/account-1/mailboxes/messages?mailbox=Nope" });
  assert.equal(missing.statusCode, 404);
});

test("other mailboxes stay behind the local-only gate", async () => {
  const { app } = await setup(naverMailboxes);
  const remote = { remoteAddress: "203.0.113.5" };
  const list = await app.inject({
    url: "/accounts/account-1/mailboxes/messages?mailbox=Work",
    ...remote
  });
  assert.equal(list.statusCode, 403);
  const detail = await app.inject({
    url: "/accounts/account-1/messages/7?mailbox=Trash",
    ...remote
  });
  assert.equal(detail.statusCode, 404);
});

test("mailbox roles can be corrected and reset", async () => {
  const { app, accounts } = await setup(naverMailboxes);
  const set = await app.inject({
    method: "PUT",
    url: "/accounts/account-1/mailbox-roles",
    payload: { role: "trash", mailbox: "Work" }
  });
  assert.equal(set.statusCode, 200);
  assert.equal(set.json().find((item: MailboxInfo) => item.role === "trash").path, "Work");
  assert.deepEqual((await accounts.getAccount("account-1"))?.mailboxRoles, { trash: "Work" });
  const unknown = await app.inject({
    method: "PUT",
    url: "/accounts/account-1/mailbox-roles",
    payload: { role: "trash", mailbox: "Nope" }
  });
  assert.equal(unknown.statusCode, 400);
  const reset = await app.inject({
    method: "PUT",
    url: "/accounts/account-1/mailbox-roles",
    payload: { role: "trash", mailbox: null }
  });
  assert.equal(reset.json().find((item: MailboxInfo) => item.role === "trash").path, "Trash");
  assert.equal((await accounts.getAccount("account-1"))?.mailboxRoles, undefined);
});

function syncWorker(accounts: InMemoryAccountRepository, imap: object) {
  return new MailSyncWorker(accounts, imap as ImapReceiver, {} as Pop3Receiver, {} as PushNotifier, {
    mailbox: "INBOX",
    pop3PollIntervalMs: 60_000,
    imapReconnectBaseDelayMs: 1,
    imapReconnectMaxDelayMs: 1,
    backfillYieldMs: 0
  });
}

test("reconcile applies changes made elsewhere and drops mail moved away", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = mailAccount();
  await accounts.addAccount(account);
  await accounts.saveIncomingMessage(message("1"));
  await accounts.saveIncomingMessage(message("2", "INBOX", { seen: true }));
  await accounts.saveIncomingMessage(message("3"));
  const batches: MessageChanges[] = [];
  const original = accounts.applyMessageChanges.bind(accounts);
  accounts.applyMessageChanges = async (id, changes) => {
    batches.push(changes);
    await original(id, changes);
  };
  const worker = syncWorker(accounts, {
    fetchFlagStates: async (_account: MailAccount, _mailbox: string, uids: number[]) => {
      assert.deepEqual([...uids].sort(), [1, 2, 3]);
      // 1 read in webmail, 2 unchanged, 3 moved or deleted elsewhere.
      return new Map([
        [1, { seen: true, flagged: true }],
        [2, { seen: true, flagged: false }]
      ]);
    }
  });
  await worker.reconcileMessages(account);
  const stored = await accounts.listInbox("demo-user");
  assert.deepEqual(stored.map((item) => item.providerMessageId).sort(), ["1", "2"]);
  // One write for the whole batch, not one per message.
  assert.deepEqual(batches, [{ deleted: ["3"], flags: [["1", { seen: true, flagged: true }]] }]);
});

test("a failed reconcile drops nothing", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = mailAccount();
  await accounts.addAccount(account);
  await accounts.saveIncomingMessage(message("1"));
  const worker = syncWorker(accounts, {
    fetchFlagStates: async () => {
      throw new Error("UIDVALIDITY changed.");
    }
  });
  await worker.reconcileMessages(account);
  assert.equal((await accounts.listInbox("demo-user")).length, 1);
});

test("backfill does not restore mail that reconcile dropped meanwhile", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = { ...mailAccount(), lastSyncedAt: now };
  await accounts.addAccount(account);
  await accounts.saveIncomingMessage(message("1"));
  await accounts.saveIncomingMessage(message("2"));
  const worker = syncWorker(accounts, {
    fetchLatestBatches: async () => undefined,
    fetchSummariesByUid: async (_a: MailAccount, _m: string, uids: number[]) => {
      // Moved away in webmail while the backfill waited for the server.
      await accounts.deleteMessage(account.id, "2");
      return {
        uidValidity: "1",
        messages: uids.map((uid) => ({ ...message(String(uid)), messageId: `<m${uid}@x>` }))
      };
    }
  });
  await worker.syncAccount(account);
  await worker.backfillSettled(account.id);
  const stored = await accounts.listInbox("demo-user");
  assert.deepEqual(stored.map((item) => item.providerMessageId), ["1"]);
  assert.equal(stored[0].messageId, "<m1@x>");
  await worker.stop();
});

test("giving a folder a new role drops its old one", async () => {
  const { app, accounts } = await setup(naverMailboxes);
  await app.inject({
    method: "PUT",
    url: "/accounts/account-1/mailbox-roles",
    payload: { role: "trash", mailbox: "Work" }
  });
  const archive = await app.inject({
    method: "PUT",
    url: "/accounts/account-1/mailbox-roles",
    payload: { role: "archive", mailbox: "Work" }
  });
  assert.deepEqual((await accounts.getAccount("account-1"))?.mailboxRoles, { archive: "Work" });
  const roles = archive.json() as MailboxInfo[];
  assert.equal(roles.find((item) => item.path === "Work")?.role, "archive");
  assert.equal(roles.find((item) => item.path === "Trash")?.role, "trash");
});

test("mailto unsubscribe uses the message of the opened folder", async () => {
  const sent: string[][] = [];
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(mailAccount());
  await accounts.saveIncomingMessage(message("7", "INBOX", {
    unsubscribe: { mailto: { address: "inbox-list@example.com" } }
  }));
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    sender: { send: async (_account: MailAccount, draft: { to: string[] }) => { sent.push(draft.to); } },
    fetchMessageSummary: async (_account: MailAccount, id: string, mailbox: string) =>
      mailbox === "Work" && id === "7"
        ? message("7", "Work", { unsubscribe: { mailto: { address: "work-list@example.com" } } })
        : null
  } as never);
  const response = await app.inject({
    method: "POST",
    url: "/accounts/account-1/messages/7/unsubscribe?mailbox=Work"
  });
  assert.equal(response.statusCode, 202);
  assert.deepEqual(sent, [["work-list@example.com"]]);
});

test("reconcile results from before a UIDVALIDITY change are thrown away", async () => {
  const accounts = new InMemoryAccountRepository();
  const account = { ...mailAccount(), uidValidity: "1" };
  await accounts.addAccount(account);
  await accounts.saveIncomingMessage(message("1"));
  const worker = syncWorker(accounts, {
    fetchFlagStates: async () => {
      // A sync saw a new numbering meanwhile and re-imported UID 1 as other mail.
      account.uidValidity = "2";
      await accounts.updateAccount(account);
      return new Map();
    }
  });
  await worker.reconcileMessages(account);
  assert.equal((await accounts.listInbox("demo-user")).length, 1);
});

test("mail moved into INBOX is stored right away under its new UID", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(mailAccount());
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    fetchMessageSummary: async (_account: MailAccount, id: string, mailbox: string) =>
      mailbox === "Work" && id === "5" ? message("5", "Work")
        : mailbox === "INBOX" && id === "42" ? message("42", "INBOX") : null,
    listMailboxes: async () => naverMailboxes,
    moveMessage: async () => "42"
  } as never);
  const response = await app.inject({
    method: "POST",
    url: "/accounts/account-1/messages/5/move?mailbox=Work",
    payload: { action: "move", destination: "INBOX" }
  });
  assert.equal(response.statusCode, 200);
  assert.deepEqual(
    (await accounts.listInbox("demo-user")).map((item) => item.providerMessageId),
    ["42"]
  );
});

test("opening a message does not restore it after it was dropped meanwhile", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(mailAccount());
  await accounts.saveIncomingMessage(message("7"));
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    fetchMessageContent: async () => {
      // Reconciled away while the body was loading.
      await accounts.deleteMessage("account-1", "7");
      return {
        text: "body",
        attachments: [],
        links: [],
        unsubscribe: null
      };
    }
  } as never);
  const detail = await app.inject({ url: "/accounts/account-1/messages/7" });
  assert.equal(detail.statusCode, 200);
  assert.equal((await accounts.listInbox("demo-user")).length, 0);
});

test("a conversation includes the user's replies from Sent, read live", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(mailAccount());
  const t0 = new Date(Date.UTC(2026, 0, 1, 9));
  const t1 = new Date(Date.UTC(2026, 0, 1, 10));
  const t2 = new Date(Date.UTC(2026, 0, 1, 11));
  await accounts.saveIncomingMessage(message("1", "INBOX", { messageId: "<root@x>", receivedAt: t0 }));
  await accounts.saveIncomingMessage(message("2", "INBOX", {
    messageId: "<b@x>", inReplyTo: "<mine@x>", references: ["<root@x>", "<mine@x>"], receivedAt: t2
  }));
  const asked: string[][] = [];
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    listMailboxes: async () => naverMailboxes,
    findReplies: async (_account: MailAccount, mailbox: string, ids: string[]) => {
      asked.push([mailbox, ...ids]);
      return [
        // The user's reply: names only its parent.
        message("7", "Sent Messages", { messageId: "<mine@x>", inReplyTo: "<root@x>", receivedAt: t1 }),
        // Unrelated reply in Sent.
        message("8", "Sent Messages", { messageId: "<other@x>", inReplyTo: "<elsewhere@x>", receivedAt: t1 })
      ];
    }
  } as never);
  const list = await app.inject({ url: "/accounts/account-1/messages" });
  const threadId = list.json()[0].threadId as string;
  const thread = await app.inject({ url: `/accounts/account-1/threads/${encodeURIComponent(threadId)}` });
  assert.deepEqual(
    thread.json().map((item: { id: string; mailbox: string }) => [item.id, item.mailbox]),
    [["1", "INBOX"], ["7", "Sent Messages"], ["2", "INBOX"]]
  );
  assert.equal(asked[0][0], "Sent Messages");
  // Newest first, so the cap in findReplies keeps the latest parents.
  assert.deepEqual(asked[0].slice(1), ["<b@x>", "<root@x>"]);

  // Remote clients keep the stored conversation only.
  const remote = await app.inject({
    url: `/accounts/account-1/threads/${encodeURIComponent(threadId)}`,
    remoteAddress: "203.0.113.5"
  });
  assert.equal(remote.json().length, 2);
});
