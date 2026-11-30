import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import type { IncomingMessageSummary, MailAccount, OutgoingMessageDraft } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { SendQueue } from "../src/mail/SendQueue.js";
import { ScheduledSendStore } from "../src/mail/ScheduledSendStore.js";
import { answeredInInbox, FollowUpStore, type FollowUp, type FollowUpClock } from "../src/workers/FollowUpStore.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";

function fakeClock(start: number) {
  let now = start;
  const timers: Array<{ at: number; callback: () => void; handle: object }> = [];
  const clock: FollowUpClock = {
    now: () => now,
    setTimeout: (callback, ms) => {
      const handle = {};
      timers.push({ at: now + ms, callback, handle });
      return handle;
    },
    clearTimeout: (handle) => {
      const index = timers.findIndex((item) => item.handle === handle);
      if (index >= 0) timers.splice(index, 1);
    }
  };
  const advance = async (ms: number) => {
    now += ms;
    for (const timer of timers.filter((item) => item.at <= now)) {
      timers.splice(timers.indexOf(timer), 1);
      timer.callback();
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  };
  return { clock, advance };
}

// File writes run on the real event loop: wait for their outcome instead of a
// fixed delay, which a loaded CI machine can outlast.
async function until(condition: () => boolean, ms = 2000) {
  for (let waited = 0; !condition() && waited < ms; waited += 10) {
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
}

const day = 24 * 60 * 60_000;
const incoming = (extra: Partial<IncomingMessageSummary>): IncomingMessageSummary => ({
  accountId: "a1",
  providerMessageId: "9",
  mailbox: "INBOX",
  from: "boss@example.com",
  subject: "Re: Plan",
  receivedAt: new Date(),
  hasAttachments: false,
  ...extra
});

test("a follow-up reminds once when nobody answers in time", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const due: FollowUp[] = [];
  const store = new FollowUpStore(undefined, async (item) => {
    due.push(item);
  }, clock);
  await store.addFollowUp({
    accountId: "a1",
    messageId: "<sent@x>",
    subject: "Plan",
    to: ["boss@example.com"],
    dueAt: new Date(start + 3 * day).toISOString()
  });
  await advance(2 * day);
  assert.equal(due.length, 0);
  await advance(day);
  assert.deepEqual(due.map((item) => item.subject), ["Plan"]);
  assert.equal(store.listFollowUps(new Set(["a1"])).length, 0);
});

test("a reply that names the sent mail ends its follow-up", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const due: FollowUp[] = [];
  const store = new FollowUpStore(undefined, async (item) => {
    due.push(item);
  }, clock);
  await store.addFollowUp({
    accountId: "a1",
    messageId: "<sent@x>",
    subject: "Plan",
    to: [],
    dueAt: new Date(start + day).toISOString()
  });
  await store.incoming(incoming({ references: ["<root@x>", "<sent@x>"] }));
  await advance(2 * day);
  assert.equal(due.length, 0);
});

async function app(scheduled?: ScheduledSendStore) {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "me@example.com",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "s",
    createdAt: new Date(), updatedAt: new Date()
  } as MailAccount);
  await accounts.saveIncomingMessage(incoming({ messageId: "<ask@x>" }));
  const followUps = new FollowUpStore(undefined, async () => undefined);
  const sender = {
    send: async (_account: MailAccount, draft: OutgoingMessageDraft) => ({
      providerMessageId: `<sent-${draft.subject}@x>`,
      accepted: draft.to,
      rejected: []
    })
  };
  const server = Fastify();
  await registerRoutes(server, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    followUps,
    scheduled,
    sender,
    sendQueue: new SendQueue(sender as never),
    // Mail on the server that was never imported (a search result).
    fetchMessageSummary: async (_account: MailAccount, id: string, mailbox = "INBOX") =>
      id === "77" ? incoming({ providerMessageId: "77", mailbox, messageId: "<old@x>" })
        // UID 9 in Archive is other mail than the stored INBOX UID 9.
        : id === "9" && mailbox === "Archive" ? incoming({ mailbox, messageId: "<archived@x>" })
        : null
  } as never);
  return { server, followUps, accounts };
}

test("reply later is marked, listed, and cleared by sending the reply", async () => {
  const { server } = await app();
  assert.equal((await server.inject({ method: "POST", url: "/accounts/a1/messages/9/reply-later" })).statusCode, 204);
  const listed = await server.inject({ url: "/reply-later" });
  assert.deepEqual(listed.json().map((item: { id: string }) => item.id), ["9"]);

  const sent = await server.inject({
    method: "POST",
    url: "/mail/send",
    payload: { accountId: "a1", to: ["boss@example.com"], subject: "Re: Plan", inReplyTo: "<ask@x>", delaySeconds: 0 }
  });
  assert.equal(sent.statusCode, 202);
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.deepEqual((await server.inject({ url: "/reply-later" })).json(), []);
});

test("a scheduled reply clears reply later and starts its follow-up when it is sent", async () => {
  const scheduled = new ScheduledSendStore(undefined);
  const { server, followUps } = await app(scheduled);
  await server.inject({ method: "POST", url: "/accounts/a1/messages/9/reply-later" });
  const created = await server.inject({
    method: "POST",
    url: "/mail/schedule",
    payload: {
      accountId: "a1", to: ["boss@example.com"], subject: "Re: Plan", inReplyTo: "<ask@x>",
      followUpDays: 3, sendAt: new Date(Date.now() + 60 * 60_000).toISOString()
    }
  });
  assert.equal(created.statusCode, 201);
  // Nothing changes until the mail actually goes out.
  assert.equal((await server.inject({ url: "/reply-later" })).json().length, 1);
  assert.deepEqual(followUps.listFollowUps(new Set(["a1"])), []);

  await scheduled.onDue(scheduled.get(created.json().id)!);
  assert.deepEqual((await server.inject({ url: "/reply-later" })).json(), []);
  assert.deepEqual(followUps.listFollowUps(new Set(["a1"])).map((item) => item.messageId), ["<sent-Re: Plan@x>"]);
  scheduled.stop();
  followUps.stop();
});

test("mail opened from a search can be marked for reply later and is listed", async () => {
  const { server } = await app();
  assert.equal((await server.inject({ method: "POST", url: "/accounts/a1/messages/77/reply-later" })).statusCode, 204);
  const listed = await server.inject({ url: "/reply-later" });
  assert.deepEqual(listed.json().map((item: { id: string }) => item.id), ["77"]);
  assert.equal((await server.inject({ method: "POST", url: "/accounts/a1/messages/78/reply-later" })).statusCode, 404);
});

test("sending with followUpDays records a follow-up that can be cancelled", async () => {
  const { server } = await app();
  await server.inject({
    method: "POST",
    url: "/mail/send",
    payload: { accountId: "a1", to: ["boss@example.com"], subject: "Plan", followUpDays: 3, delaySeconds: 0 }
  });
  await new Promise((resolve) => setTimeout(resolve, 30));
  const list = (await server.inject({ url: "/follow-ups" })).json();
  assert.equal(list.length, 1);
  assert.equal(list[0].messageId, "<sent-Plan@x>");
  const bad = await server.inject({
    method: "POST",
    url: "/mail/send",
    payload: { accountId: "a1", to: ["boss@example.com"], subject: "x", followUpDays: 90, delaySeconds: 0 }
  });
  assert.notEqual(bad.statusCode, 202);
  assert.equal((await server.inject({ method: "DELETE", url: `/follow-ups/${list[0].id}` })).statusCode, 204);
  assert.deepEqual((await server.inject({ url: "/follow-ups" })).json(), []);
});

test("a reminder already due at startup waits for the first sync", async () => {
  const { mkdtemp } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const filePath = join(await mkdtemp(join(tmpdir(), "follow-")), "follow-ups.json");
  const start = Date.UTC(2026, 0, 1);
  const first = new FollowUpStore(filePath, async () => undefined, fakeClock(start).clock);
  await first.addFollowUp({ accountId: "a1", messageId: "<sent@x>", subject: "Plan", to: [], dueAt: new Date(start + day).toISOString() });
  first.stop();
  // Restarted two days later; the reply arrived while the server was off.
  const { clock, advance } = fakeClock(start + 2 * day);
  const due: FollowUp[] = [];
  const second = new FollowUpStore(filePath, async (item) => {
    due.push(item);
  }, clock, 60_000);
  await second.load();
  await second.incoming(incoming({ inReplyTo: "<sent@x>" }));
  await advance(60_000);
  assert.equal(due.length, 0);
});

test("a reply-later mark does not stick to another message with the same UID", async () => {
  const store = new FollowUpStore(undefined, async () => undefined);
  await store.mark(incoming({ messageId: "<ask@x>" }));
  assert.equal(store.isMarked("a1", "9", "<ask@x>"), true);
  // UIDVALIDITY reset: UID 9 is now another message.
  assert.equal(store.isMarked("a1", "9", "<other@x>"), false);
});

test("a failed send keeps its reminder setting for recovery", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "me@example.com",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "s",
    createdAt: new Date(), updatedAt: new Date()
  } as MailAccount);
  const sender = { send: async () => { throw new Error("SMTP down"); } };
  const server = Fastify();
  await registerRoutes(server, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    followUps: new FollowUpStore(undefined, async () => undefined),
    sender,
    sendQueue: new SendQueue(sender as never)
  } as never);
  const { id } = (await server.inject({
    method: "POST",
    url: "/mail/send",
    payload: { accountId: "a1", to: ["boss@example.com"], subject: "Plan", followUpDays: 3, delaySeconds: 0 }
  })).json();
  await new Promise((resolve) => setTimeout(resolve, 30));
  const status = (await server.inject({ url: `/mail/send/${id}` })).json();
  assert.equal(status.status, "failed");
  assert.equal(status.draft.followUpDays, 3);
});

test("an account deleted while its mail was being sent gets no follow-up", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "me@example.com",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "s",
    createdAt: new Date(), updatedAt: new Date()
  } as MailAccount);
  const followUps = new FollowUpStore(undefined, async () => undefined);
  let release: () => void = () => undefined;
  const gate = new Promise<void>((resolve) => { release = resolve; });
  const sender = {
    send: async (_account: MailAccount, draft: OutgoingMessageDraft) => {
      await gate;
      return { providerMessageId: "<sent@x>", accepted: draft.to, rejected: [] };
    }
  };
  const server = Fastify();
  await registerRoutes(server, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    followUps,
    sender,
    sendQueue: new SendQueue(sender as never)
  } as never);
  const sent = await server.inject({
    method: "POST",
    url: "/mail/send",
    payload: { accountId: "a1", to: ["boss@example.com"], subject: "Plan", followUpDays: 3, delaySeconds: 0 }
  });
  assert.equal(sent.statusCode, 202);
  await new Promise((resolve) => setTimeout(resolve, 10));
  await accounts.deleteAccount("a1");
  await followUps.removeAccount("a1");
  release();
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.deepEqual(followUps.listFollowUps(new Set(["a1"])), []);
  followUps.stop();
});

test("a follow-up whose save failed is not left waiting without a timer", async () => {
  const { mkdtemp, writeFile } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const dir = await mkdtemp(join(tmpdir(), "follow-"));
  // A file where the data folder should be: every write fails.
  await writeFile(join(dir, "data"), "x");
  const store = new FollowUpStore(join(dir, "data", "follow-ups.json"), async () => undefined);
  await assert.rejects(store.addFollowUp({
    accountId: "a1", messageId: "<sent@x>", subject: "Plan", to: [], dueAt: new Date(Date.now() + day).toISOString()
  }));
  assert.deepEqual(store.listFollowUps(new Set(["a1"])), []);
  store.stop();
});

test("a reply that arrived before the send was confirmed ends the follow-up", async () => {
  const { server, followUps, accounts } = await app();
  await accounts.saveIncomingMessage(incoming({ providerMessageId: "10", inReplyTo: "<sent-Plan@x>" }));
  await server.inject({
    method: "POST",
    url: "/mail/send",
    payload: { accountId: "a1", to: ["boss@example.com"], subject: "Plan", followUpDays: 3, delaySeconds: 0 }
  });
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.deepEqual(followUps.listFollowUps(new Set(["a1"])), []);
  followUps.stop();
});

test("a reply-later mark whose save failed is rolled back both ways", async () => {
  const { mkdtemp, writeFile, rm, mkdir } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const dir = await mkdtemp(join(tmpdir(), "follow-"));
  await mkdir(join(dir, "data"));
  const store = new FollowUpStore(join(dir, "data", "follow-ups.json"), async () => undefined);
  const breakDisk = async () => {
    await rm(join(dir, "data"), { recursive: true });
    await writeFile(join(dir, "data"), "x");
  };
  const fixDisk = async () => {
    await rm(join(dir, "data"));
    await mkdir(join(dir, "data"));
  };
  await breakDisk();
  await assert.rejects(store.mark(incoming({ messageId: "<a@x>" })));
  assert.equal(store.isMarked("a1", "9", "<a@x>"), false);
  await fixDisk();
  await store.mark(incoming({ messageId: "<a@x>" }));
  await breakDisk();
  await assert.rejects(store.unmark("a1", "9"));
  assert.equal(store.isMarked("a1", "9", "<a@x>"), true);
  store.stop();
});

test("a follow-up whose cancel failed to save stays listed and still reminds", async () => {
  const { mkdtemp, writeFile, rm, mkdir } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const dir = await mkdtemp(join(tmpdir(), "follow-"));
  await mkdir(join(dir, "data"));
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const due: FollowUp[] = [];
  const store = new FollowUpStore(join(dir, "data", "follow-ups.json"), async (item) => {
    due.push(item);
  }, clock);
  const item = await store.addFollowUp({
    accountId: "a1", messageId: "<sent@x>", subject: "Plan", to: [], dueAt: new Date(start + day).toISOString()
  });
  await rm(join(dir, "data"), { recursive: true });
  await writeFile(join(dir, "data"), "x");
  await assert.rejects(store.cancelFollowUp(item.id));
  assert.equal(store.listFollowUps(new Set(["a1"])).length, 1);
  // Once the disk works again, the reminder still fires.
  await rm(join(dir, "data"));
  await mkdir(join(dir, "data"));
  await advance(day);
  assert.equal(due.length, 1);
  store.stop();
});

test("a stored reply still counts when the save that ended the follow-up was lost", () => {
  const followUp = { accountId: "a1", messageId: "<sent@x>" };
  assert.equal(answeredInInbox([incoming({ inReplyTo: "<sent@x>" })], followUp), true);
  assert.equal(answeredInInbox([incoming({ references: ["<root@x>", "<sent@x>"] })], followUp), true);
  assert.equal(answeredInInbox([incoming({ accountId: "a2", inReplyTo: "<sent@x>" })], followUp), false);
  assert.equal(answeredInInbox([incoming({ inReplyTo: "<other@x>" })], followUp), false);
});

test("a due follow-up whose removal failed to save is retried, not lost", async () => {
  const { mkdtemp, writeFile, rm, mkdir } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const dir = await mkdtemp(join(tmpdir(), "follow-"));
  await mkdir(join(dir, "data"));
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const due: FollowUp[] = [];
  const store = new FollowUpStore(join(dir, "data", "follow-ups.json"), async (item) => {
    due.push(item);
  }, clock);
  await store.addFollowUp({
    accountId: "a1", messageId: "<sent@x>", subject: "Plan", to: [], dueAt: new Date(start + day).toISOString()
  });
  await rm(join(dir, "data"), { recursive: true });
  await writeFile(join(dir, "data"), "x");
  await advance(day);
  // The removal's save fails, so the follow-up comes back.
  await until(() => store.listFollowUps(new Set(["a1"])).length === 1);
  assert.equal(due.length, 0);
  assert.equal(store.listFollowUps(new Set(["a1"])).length, 1);
  await rm(join(dir, "data"));
  await mkdir(join(dir, "data"));
  await advance(60_000);
  await until(() => due.length === 1);
  assert.equal(due.length, 1);
  assert.equal(store.listFollowUps(new Set(["a1"])).length, 0);
  store.stop();
});

test("a failed save is not written by a save queued right behind it", async () => {
  const { mkdtemp, readFile, mkdir } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const fs = await import("node:fs/promises");
  const dir = await mkdtemp(join(tmpdir(), "follow-"));
  await mkdir(join(dir, "data"));
  const filePath = join(dir, "data", "follow-ups.json");
  // The first write fails once (as with ENOSPC); the second succeeds.
  const realWriteFile = fs.writeFile;
  let calls = 0;
  const failing = (async (...args: Parameters<typeof realWriteFile>) => {
    calls += 1;
    if (calls === 1) throw Object.assign(new Error("no space"), { code: "ENOSPC" });
    return realWriteFile(...args);
  }) as typeof realWriteFile;
  const store = new FollowUpStore(filePath, async () => undefined, undefined, undefined, failing);
  const first = store.mark(incoming({ providerMessageId: "1", messageId: "<one@x>" }));
  const second = store.mark(incoming({ providerMessageId: "2", messageId: "<two@x>" }));
  await assert.rejects(first);
  await second;
  const saved = JSON.parse(await readFile(filePath, "utf8"));
  assert.deepEqual(saved.replyLater.map((mark: { providerMessageId: string }) => mark.providerMessageId), ["2"]);
  store.stop();
});

test("an automatic unmark whose save failed is restored and retried until saved", async () => {
  const { mkdtemp, readFile, mkdir } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const fs = await import("node:fs/promises");
  const dir = await mkdtemp(join(tmpdir(), "follow-"));
  await mkdir(join(dir, "data"));
  const filePath = join(dir, "data", "follow-ups.json");
  const realWriteFile = fs.writeFile;
  let failNext = false;
  const write = (async (...args: Parameters<typeof realWriteFile>) => {
    if (failNext) {
      failNext = false;
      throw Object.assign(new Error("no space"), { code: "ENOSPC" });
    }
    return realWriteFile(...args);
  }) as typeof realWriteFile;
  const { clock, advance } = fakeClock(Date.UTC(2026, 0, 1));
  const store = new FollowUpStore(filePath, async () => undefined, clock, undefined, write);
  await store.mark(incoming({ messageId: "<ask@x>" }));
  failNext = true;
  await assert.rejects(store.replied("a1", "<ask@x>"));
  // Kept, matching the file, rather than vanishing until a restart.
  assert.equal(store.isMarked("a1", "9", "<ask@x>"), true);
  await advance(60_000);
  assert.equal(store.isMarked("a1", "9", "<ask@x>"), false);
  assert.deepEqual(JSON.parse(await readFile(filePath, "utf8")).replyLater, []);
  store.stop();
});

test("a retried automatic unmark leaves a mark the user set again", async () => {
  const { mkdtemp, mkdir } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const fs = await import("node:fs/promises");
  const dir = await mkdtemp(join(tmpdir(), "follow-"));
  await mkdir(join(dir, "data"));
  const realWriteFile = fs.writeFile;
  let failNext = false;
  const write = (async (...args: Parameters<typeof realWriteFile>) => {
    if (failNext) {
      failNext = false;
      throw Object.assign(new Error("no space"), { code: "ENOSPC" });
    }
    return realWriteFile(...args);
  }) as typeof realWriteFile;
  const { clock, advance } = fakeClock(Date.UTC(2026, 0, 1));
  const store = new FollowUpStore(join(dir, "data", "follow-ups.json"), async () => undefined, clock, undefined, write);
  await store.mark(incoming({ messageId: "<ask@x>" }));
  failNext = true;
  await assert.rejects(store.replied("a1", "<ask@x>"));
  // Within the minute the user unmarks and marks it again.
  await store.unmark("a1", "9");
  await store.mark(incoming({ messageId: "<ask@x>" }));
  await advance(60_000);
  assert.equal(store.isMarked("a1", "9", "<ask@x>"), true);
  store.stop();
});

test("reply later in another folder keeps that folder and leaves the INBOX UID alone", async () => {
  const { server, followUps } = await app();
  const url = "/accounts/a1/messages/77/reply-later?mailbox=Archive";
  assert.equal((await server.inject({ method: "POST", url })).statusCode, 204);
  assert.equal(followUps.isMarked("a1", "77", "<old@x>", "Archive"), true);
  assert.equal(followUps.isMarked("a1", "77", "<old@x>"), false);
  const listed = (await server.inject({ url: "/reply-later" })).json();
  assert.deepEqual(listed.map((item: { id: string; mailbox: string }) => [item.id, item.mailbox]), [["77", "Archive"]]);
  // Unmarking INBOX UID 77 must not clear the Archive mark.
  await server.inject({ method: "DELETE", url: "/accounts/a1/messages/77/reply-later" });
  assert.equal(followUps.isMarked("a1", "77", "<old@x>", "Archive"), true);
  assert.equal((await server.inject({ method: "DELETE", url })).statusCode, 204);
  assert.deepEqual((await server.inject({ url: "/reply-later" })).json(), []);
});

test("an Archive mark on UID 9 does not mark INBOX UID 9", async () => {
  const { server, followUps } = await app();
  assert.equal(
    (await server.inject({ method: "POST", url: "/accounts/a1/messages/9/reply-later?mailbox=Archive" })).statusCode,
    204
  );
  assert.equal(followUps.isMarked("a1", "9", "<archived@x>", "Archive"), true);
  assert.equal(followUps.isMarked("a1", "9", "<ask@x>"), false);
});

test("saved marks without a folder load as INBOX", async () => {
  const { mkdtemp, writeFile } = await import("node:fs/promises");
  const { tmpdir } = await import("node:os");
  const { join } = await import("node:path");
  const filePath = join(await mkdtemp(join(tmpdir(), "follow-")), "follow-ups.json");
  await writeFile(filePath, JSON.stringify({
    replyLater: [{ accountId: "a1", providerMessageId: "9", messageId: "<ask@x>", markedAt: new Date().toISOString() }],
    followUps: []
  }));
  const store = new FollowUpStore(filePath, async () => undefined);
  await store.load();
  assert.equal(store.isMarked("a1", "9", "<ask@x>"), true);
  assert.equal(store.isMarked("a1", "9", "<ask@x>", "Archive"), false);
  assert.equal(store.listMarks(new Set(["a1"]))[0]?.mailbox, "INBOX");
  assert.equal(await store.unmark("a1", "9"), true);
});

test("a failed reply-later clear does not drop the follow-up set on that reply", async () => {
  const { server, followUps } = await app();
  followUps.replied = async () => {
    throw Object.assign(new Error("disk full"), { code: "ENOSPC" });
  };
  await server.inject({
    method: "POST",
    url: "/mail/send",
    payload: {
      accountId: "a1", to: ["boss@example.com"], subject: "Re: Plan",
      inReplyTo: "<ask@x>", followUpDays: 3, delaySeconds: 0
    }
  });
  await new Promise((resolve) => setTimeout(resolve, 30));
  const list = (await server.inject({ url: "/follow-ups" })).json();
  assert.equal(list.length, 1);
  // Cancel it so its reminder timer does not keep the test process alive.
  await server.inject({ method: "DELETE", url: `/follow-ups/${list[0].id}` });
});
