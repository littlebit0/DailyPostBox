import assert from "node:assert/strict";
import test from "node:test";
import { mkdtemp, readFile, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import Fastify from "fastify";
import type { MailAccount, OutgoingMessageDraft } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { ScheduledSendStore, type ScheduleClock } from "../src/mail/ScheduledSendStore.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";

function fakeClock(start: number) {
  let now = start;
  const timers: Array<{ at: number; callback: () => void; handle: object }> = [];
  const clock: ScheduleClock = {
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

const draft = (subject = "later"): OutgoingMessageDraft => ({
  accountId: "a1",
  to: ["x@example.com"],
  subject,
  text: "hello"
});

test("a scheduled mail is sent at its time and then removed", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  const sent: string[] = [];
  store.onDue = async (entry) => {
    sent.push(entry.draft.subject);
  };
  await store.add("a1", draft(), new Date(start + 60 * 60_000));
  await advance(59 * 60_000);
  assert.deepEqual(sent, []);
  await advance(60_000);
  assert.deepEqual(sent, ["later"]);
  assert.equal(store.list(new Set(["a1"])).length, 0);
});

test("waits longer than setTimeout's limit are re-armed, not fired early", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  let sent = 0;
  store.onDue = async () => {
    sent += 1;
  };
  const day = 24 * 60 * 60_000;
  await store.add("a1", draft(), new Date(start + 40 * day));
  await advance(2 ** 31 - 1); // ~24.8 days: the first timer fires
  assert.equal(sent, 0);
  await advance(40 * day);
  assert.equal(sent, 1);
});

test("a failed send stays with its reason and can be rescheduled", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  let fail = true;
  store.onDue = async () => {
    if (fail) throw new Error("SMTP down");
  };
  const entry = await store.add("a1", draft(), new Date(start + 60_000));
  await advance(60_000);
  assert.equal(store.get(entry.id)?.status, "failed");
  assert.equal(store.get(entry.id)?.error, "SMTP down");
  fail = false;
  await store.update(entry.id, { sendAt: new Date(start + 5 * 60_000) });
  await advance(5 * 60_000);
  assert.equal(store.get(entry.id), undefined);
});

test("scheduled mail survives a restart; one cut off mid-send is not sent twice", async () => {
  const dir = await mkdtemp(join(tmpdir(), "scheduled-"));
  const filePath = join(dir, "scheduled-sends.json");
  const start = Date.UTC(2026, 0, 1);
  const first = new ScheduledSendStore(filePath, fakeClock(start).clock);
  await first.add("a1", draft("tomorrow"), new Date(start + 24 * 60 * 60_000));
  await first.stop();
  const saved = JSON.parse(await readFile(filePath, "utf8"));
  assert.equal(saved[0].draft.subject, "tomorrow");
  assert.equal((await stat(filePath)).mode & 0o777, 0o600);

  saved.push({ ...saved[0], id: "cut", status: "sending" });
  await writeFile(filePath, JSON.stringify(saved));
  const { clock, advance } = fakeClock(start + 25 * 60 * 60_000);
  const second = new ScheduledSendStore(filePath, clock);
  const sent: string[] = [];
  second.onDue = async (entry) => {
    sent.push(entry.id);
  };
  await second.load();
  await advance(0);
  assert.deepEqual(sent, [saved[0].id]);
  assert.equal(second.get("cut")?.status, "failed");
});

async function app() {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1",
    userId: "demo-user",
    providerId: "naver",
    emailAddress: "me@example.com",
    authMode: "app-password",
    incomingProtocol: "imap",
    encryptedSecretRef: "secret",
    createdAt: new Date(),
    updatedAt: new Date()
  } as MailAccount);
  const scheduled = new ScheduledSendStore(undefined);
  const sent: OutgoingMessageDraft[] = [];
  const server = Fastify();
  await registerRoutes(server, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    scheduled,
    sender: {
      send: async (_account: MailAccount, item: OutgoingMessageDraft) => {
        sent.push(item);
        return { accepted: item.to, rejected: [] };
      }
    }
  } as never);
  return { server, scheduled, sent, accounts };
}

test("schedule, list, edit and cancel through the API", async () => {
  const { server, scheduled, sent, accounts } = await app();
  const inAnHour = new Date(Date.now() + 60 * 60_000).toISOString();
  const tooSoon = await server.inject({
    method: "POST",
    url: "/mail/schedule",
    payload: { ...draft(), sendAt: new Date(Date.now() + 5_000).toISOString() }
  });
  assert.equal(tooSoon.statusCode, 400);

  const created = await server.inject({
    method: "POST",
    url: "/mail/schedule",
    payload: { ...draft(), sendAt: inAnHour }
  });
  assert.equal(created.statusCode, 201);
  const { id } = created.json();

  const edited = await server.inject({
    method: "PATCH",
    url: `/mail/scheduled/${id}`,
    payload: { subject: "edited" }
  });
  assert.equal(edited.json().subject, "edited");
  assert.deepEqual((await server.inject({ url: "/mail/scheduled" })).json().map((item: { id: string }) => item.id), [id]);

  // When due, it goes through the sender and records the recipients.
  await scheduled.onDue(scheduled.get(id)!);
  assert.equal(sent[0].subject, "edited");
  assert.equal((await accounts.listSentRecipients("demo-user"))[0].address, "x@example.com");

  const cancelled = await server.inject({ method: "DELETE", url: `/mail/scheduled/${id}` });
  assert.equal(cancelled.statusCode, 204);
  assert.deepEqual((await server.inject({ url: "/mail/scheduled" })).json(), []);
  await scheduled.stop();
});

test("a schedule with picked files is refused instead of dropping them", async () => {
  const { server, scheduled } = await app();
  const response = await server.inject({
    method: "POST",
    url: "/mail/schedule",
    payload: {
      ...draft(),
      sendAt: new Date(Date.now() + 60 * 60_000).toISOString(),
      attachments: [{ filename: "a.txt", contentType: "text/plain", data: "aGk=" }]
    }
  });
  assert.equal(response.statusCode, 400);
  assert.equal(response.json().code, "attachments_unsupported");
  assert.equal(scheduled.countFor("a1"), 0);
  await scheduled.stop();
});

test("editing a failed mail's text does not send it; a new time does", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  let fail = true;
  let sends = 0;
  store.onDue = async () => {
    sends += 1;
    if (fail) throw new Error("SMTP down");
  };
  const entry = await store.add("a1", draft(), new Date(start + 60_000));
  await advance(60_000);
  fail = false;
  await store.update(entry.id, { draft: draft("fixed") });
  await advance(60_000);
  assert.equal(sends, 1);
  assert.equal(store.get(entry.id)?.status, "failed");
  await store.update(entry.id, { sendAt: new Date(start + 10 * 60_000) });
  await advance(10 * 60_000);
  assert.equal(sends, 2);
  assert.equal(store.get(entry.id), undefined);
});

test("a schedule whose save failed is not kept for a later write", async () => {
  const dir = await mkdtemp(join(tmpdir(), "scheduled-"));
  const blocker = join(dir, "blocker");
  await writeFile(blocker, "x");
  // The data folder is a file: every write fails.
  const store = new ScheduledSendStore(join(blocker, "scheduled-sends.json"), fakeClock(Date.UTC(2026, 0, 1)).clock);
  await assert.rejects(store.add("a1", draft(), new Date(Date.UTC(2026, 0, 2))));
  assert.equal(store.list(new Set(["a1"])).length, 0);
});

test("stopping waits for a mail being sent right now", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  let finish: () => void = () => undefined;
  let done = false;
  store.onDue = () => new Promise<void>((resolve) => {
    finish = () => {
      done = true;
      resolve();
    };
  });
  await store.add("a1", draft(), new Date(start + 60_000));
  await advance(60_000);
  let stopped = false;
  const stopping = store.stop().then(() => {
    stopped = true;
  });
  await new Promise((resolve) => setTimeout(resolve, 10));
  assert.equal(stopped, false);
  finish();
  await stopping;
  assert.equal(done, true);
});

test("a failed save of an edit keeps the scheduled mail as it was", async () => {
  const dir = await mkdtemp(join(tmpdir(), "scheduled-"));
  const filePath = join(dir, "data", "scheduled-sends.json");
  const store = new ScheduledSendStore(filePath, fakeClock(Date.UTC(2026, 0, 1)).clock);
  const entry = await store.add("a1", draft("original"), new Date(Date.UTC(2026, 0, 2)));
  // Replace the data folder with a file: the next write fails.
  const { rm } = await import("node:fs/promises");
  await rm(join(dir, "data"), { recursive: true });
  await writeFile(join(dir, "data"), "x");
  await assert.rejects(store.update(entry.id, { draft: draft("rejected"), sendAt: new Date(Date.UTC(2026, 0, 3)) }));
  assert.equal(store.get(entry.id)?.draft.subject, "original");
  assert.equal(store.get(entry.id)?.sendAt, new Date(Date.UTC(2026, 0, 2)).toISOString());
  await store.stop();
});

test("due mail is sent at most four at a time", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  let running = 0;
  let peak = 0;
  const releases: Array<() => void> = [];
  store.onDue = () => new Promise<void>((resolve) => {
    running += 1;
    peak = Math.max(peak, running);
    releases.push(() => {
      running -= 1;
      resolve();
    });
  });
  for (let i = 0; i < 10; i += 1) await store.add("a1", draft(`m${i}`), new Date(start + 60_000));
  await advance(60_000);
  assert.equal(peak, 4);
  while (releases.length > 0) {
    releases.shift()!();
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.equal(peak, 4);
  assert.equal(store.list(new Set(["a1"])).length, 0);
});

test("a remote caller cannot redirect a scheduled forward", async () => {
  const { server, scheduled } = await app();
  const entry = await scheduled.add("a1", {
    ...draft(),
    forwardOf: { messageId: "7", parts: ["2"] }
  }, new Date(Date.now() + 60 * 60_000));
  const remote = await server.inject({
    method: "PATCH",
    url: `/mail/scheduled/${entry.id}`,
    payload: { to: ["attacker@example.com"] },
    remoteAddress: "203.0.113.5"
  });
  assert.equal(remote.statusCode, 403);
  assert.deepEqual(scheduled.get(entry.id)?.draft.to, ["x@example.com"]);
  await scheduled.stop();
});

test("mail waiting for a send slot stays scheduled, not sending", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  const releases: Array<() => void> = [];
  store.onDue = () => new Promise<void>((resolve) => releases.push(resolve));
  const ids = [];
  for (let i = 0; i < 6; i += 1) ids.push((await store.add("a1", draft(`m${i}`), new Date(start + 60_000))).id);
  await advance(60_000);
  const statuses = ids.map((id) => store.get(id)?.status);
  assert.equal(statuses.filter((status) => status === "sending").length, 4);
  assert.equal(statuses.filter((status) => status === "scheduled").length, 2);
  while (releases.length > 0) {
    releases.shift()!();
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.equal(store.list(new Set(["a1"])).length, 0);
});

test("editing the text drops a stale HTML body; a renumbered mailbox stops a forward", async () => {
  const { server, scheduled, accounts } = await app();
  const created = await server.inject({
    method: "POST",
    url: "/mail/schedule",
    payload: { ...draft(), html: "<p>old</p>", sendAt: new Date(Date.now() + 60 * 60_000).toISOString() }
  });
  const { id } = created.json();
  await server.inject({ method: "PATCH", url: `/mail/scheduled/${id}`, payload: { text: "new" } });
  assert.equal(scheduled.get(id)?.draft.html, undefined);
  assert.equal(scheduled.get(id)?.draft.text, "new");

  const forward = await scheduled.add("a1", {
    ...draft(),
    forwardOf: { messageId: "7", parts: ["2"], uidValidity: "100" }
  }, new Date(Date.now() + 60 * 60_000));
  const account = (await accounts.getAccount("a1"))!;
  account.uidValidity = "200";
  await accounts.updateAccount(account);
  await assert.rejects(scheduled.onDue(scheduled.get(forward.id)!), /changed on the server/);
  await scheduled.stop();
});

test("mail moved later while waiting for a slot is sent at its new time", async () => {
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(undefined, clock);
  const releases: Array<() => void> = [];
  const sent: string[] = [];
  store.onDue = (entry) => new Promise<void>((resolve) => {
    sent.push(entry.draft.subject);
    releases.push(resolve);
  });
  const ids = [];
  for (let i = 0; i < 5; i += 1) ids.push((await store.add("a1", draft(`m${i}`), new Date(start + 60_000))).id);
  await advance(60_000);
  assert.equal(sent.length, 4);
  // The fifth waits for a slot; the user moves it an hour later.
  await store.update(ids[4], { sendAt: new Date(start + 60 * 60_000) });
  while (releases.length > 0) {
    releases.shift()!();
    await new Promise((resolve) => setTimeout(resolve, 5));
  }
  assert.deepEqual(sent, ["m0", "m1", "m2", "m3"]);
  assert.equal(store.get(ids[4])?.status, "scheduled");
  await advance(60 * 60_000);
  assert.deepEqual(sent, ["m0", "m1", "m2", "m3", "m4"]);
  releases.shift()?.();
  await store.stop();
});

test("a cancel whose save failed keeps the mail listed and scheduled", async () => {
  const dir = await mkdtemp(join(tmpdir(), "scheduled-"));
  const filePath = join(dir, "data", "scheduled-sends.json");
  const start = Date.UTC(2026, 0, 1);
  const { clock, advance } = fakeClock(start);
  const store = new ScheduledSendStore(filePath, clock);
  const sent: string[] = [];
  store.onDue = async (entry) => {
    sent.push(entry.draft.subject);
  };
  const entry = await store.add("a1", draft("keep"), new Date(start + 60_000));
  const { rm } = await import("node:fs/promises");
  await rm(join(dir, "data"), { recursive: true });
  await writeFile(join(dir, "data"), "x");
  await assert.rejects(store.cancel(entry.id));
  // Still on disk, so it must still be shown (and can be cancelled again).
  assert.equal(store.get(entry.id)?.status, "scheduled");
  // Once the disk works again, it is still sent at its time.
  await rm(join(dir, "data"));
  const { mkdir } = await import("node:fs/promises");
  await mkdir(join(dir, "data"));
  await advance(60_000);
  assert.deepEqual(sent, ["keep"]);
  await store.stop();
});

test("a scheduled mail over 1 MiB can still be edited", async () => {
  const { server, scheduled } = await app();
  const big = "a".repeat(2 * 1024 * 1024);
  const created = await server.inject({
    method: "POST",
    url: "/mail/schedule",
    payload: { ...draft(), text: big, sendAt: new Date(Date.now() + 60 * 60_000).toISOString() }
  });
  assert.equal(created.statusCode, 201);
  const edited = await server.inject({
    method: "PATCH",
    url: `/mail/scheduled/${created.json().id}`,
    payload: { subject: "renamed", text: big }
  });
  assert.equal(edited.statusCode, 200);
  await scheduled.stop();
});
