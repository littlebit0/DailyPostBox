import assert from "node:assert/strict";
import test from "node:test";
import { mkdtemp, readFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import Fastify from "fastify";
import type { IncomingMessageSummary, MailAccount } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { apnsPayload, apnsSummaryPayload } from "../src/notifications/ApnsPushNotifier.js";
import {
  NotificationCenter,
  decide,
  defaultNotificationSettings,
  isQuiet,
  type NotificationSettings
} from "../src/notifications/NotificationCenter.js";
import type { PushNotifier, PushOptions, PushSummary } from "../src/notifications/PushNotifier.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";

const account = (extra: Partial<MailAccount> = {}): MailAccount => ({
  id: "a1",
  userId: "demo-user",
  providerId: "naver",
  emailAddress: "me@example.com",
  authMode: "app-password",
  incomingProtocol: "imap",
  encryptedSecretRef: "secret",
  createdAt: new Date(0),
  updatedAt: new Date(0),
  ...extra
});
const message = (id: string, from = "boss@example.com"): IncomingMessageSummary => ({
  accountId: "a1",
  providerMessageId: id,
  mailbox: "INBOX",
  from,
  subject: `subject ${id}`,
  receivedAt: new Date(0),
  hasAttachments: false
});
// 2026-11-30 is a Monday. Seoul is UTC+9.
const seoul = (hour: number, minute = 0, day = 30) =>
  new Date(Date.UTC(2026, 10, day, hour - 9, minute));
const nightQuiet: NotificationSettings["quietHours"] = {
  start: "23:00",
  end: "07:00",
  timeZone: "Asia/Seoul",
  weekends: false
};

function recorder() {
  const singles: Array<{ id: string; options?: PushOptions }> = [];
  const summaries: PushSummary[] = [];
  const push: PushNotifier = {
    notifyNewMessage: async (_targets, item, options) => {
      singles.push({ id: item.providerMessageId, options });
    },
    notifySummary: async (_targets, summary) => {
      summaries.push(summary);
    }
  };
  return { push, singles, summaries };
}

test("quiet hours cross midnight and can cover weekends", () => {
  assert.equal(isQuiet(nightQuiet, seoul(23, 30)), true);
  assert.equal(isQuiet(nightQuiet, seoul(6, 59)), true);
  assert.equal(isQuiet(nightQuiet, seoul(7, 0)), false);
  assert.equal(isQuiet(nightQuiet, seoul(12)), false);
  // 2026-11-28 is a Saturday.
  assert.equal(isQuiet({ ...nightQuiet!, weekends: true }, seoul(12, 0, 28)), true);
  assert.equal(isQuiet(null, seoul(23, 30)), false);
});

test("level and VIP decide who alerts", () => {
  const settings = { ...defaultNotificationSettings, vips: ["boss@example.com"] };
  assert.equal(decide(account({ notificationLevel: "vip" }), message("1"), settings, seoul(12)), "deliver");
  assert.equal(
    decide(account({ notificationLevel: "vip" }), message("1", "Ads <ads@example.com>"), settings, seoul(12)),
    "skip"
  );
  assert.equal(decide(account({ notificationsEnabled: false }), message("1"), settings, seoul(12)), "skip");
  assert.equal(
    decide(account(), message("1"), { ...settings, quietHours: nightQuiet }, seoul(23, 30)),
    "hold"
  );
});

test("a burst becomes one N-messages alert; a single message alerts alone", async () => {
  const { push, singles, summaries } = recorder();
  const center = new NotificationCenter(push, async () => [], async () => account(), {
    groupDelayMs: 10,
    now: () => seoul(12)
  });
  await center.incoming(account(), message("1"));
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.deepEqual(singles.map((item) => item.id), ["1"]);

  for (const id of ["2", "3", "4"]) await center.incoming(account(), message(id));
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.equal(singles.length, 1);
  assert.deepEqual(summaries.map((item) => [item.count, item.afterQuiet]), [[3, false]]);
  center.stop();
});

test("mail in the quiet hours is held, kept across a restart and summarized afterwards", async () => {
  const dir = await mkdtemp(join(tmpdir(), "notify-"));
  const filePath = join(dir, "notification-settings.json");
  let now = seoul(23, 30);
  const first = recorder();
  const center = new NotificationCenter(first.push, async () => [], async () => account(), {
    filePath,
    quietCheckMs: 5,
    now: () => now
  });
  await center.load();
  await center.updateSettings({ ...defaultNotificationSettings, quietHours: nightQuiet });
  await center.incoming(account(), message("1"));
  await center.incoming(account(), message("2"));
  assert.equal(first.singles.length + first.summaries.length, 0);
  center.stop();
  assert.equal(JSON.parse(await readFile(filePath, "utf8")).held.length, 2);

  // Restarted after 07:00: one summary for both, then nothing held.
  now = seoul(7, 5);
  const second = recorder();
  const restarted = new NotificationCenter(second.push, async () => [], async () => account(), {
    filePath,
    quietCheckMs: 5,
    now: () => now
  });
  await restarted.load();
  await new Promise((resolve) => setTimeout(resolve, 30));
  assert.deepEqual(second.summaries.map((item) => [item.count, item.afterQuiet]), [[2, true]]);
  assert.equal(JSON.parse(await readFile(filePath, "utf8")).held.length, 0);
  restarted.stop();
});

test("previews off hides sender and subject on the lock screen", () => {
  const hidden = apnsPayload(message("1"), { preview: false });
  assert.doesNotMatch(JSON.stringify(hidden), /boss@example\.com|subject 1/);
  assert.match(JSON.stringify(apnsPayload(message("1"))), /boss@example\.com/);
  assert.match(
    apnsSummaryPayload({ accountId: "a1", emailAddress: "me@example.com", count: 3, afterQuiet: false })
      .aps.alert.body,
    /3통/
  );
});

test("settings, VIP and level routes validate and save", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account());
  const { push } = recorder();
  const notifications = new NotificationCenter(push, async () => [], (id) => accounts.getAccount(id));
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    notifications
  } as never);

  const bad = await app.inject({
    method: "PUT",
    url: "/notification-settings",
    payload: { vips: [], quietHours: { start: "25:00", end: "07:00", timeZone: "Asia/Seoul", weekends: false }, showPreview: true }
  });
  assert.notEqual(bad.statusCode, 200);
  const badZone = await app.inject({
    method: "PUT",
    url: "/notification-settings",
    payload: { vips: [], quietHours: { ...nightQuiet, timeZone: "Mars/Base" }, showPreview: true }
  });
  assert.notEqual(badZone.statusCode, 200);

  const vip = await app.inject({
    method: "POST",
    url: "/notification-settings/vips",
    payload: { address: " Boss@Example.com ", vip: true }
  });
  assert.deepEqual(vip.json().vips, ["boss@example.com"]);

  const level = await app.inject({
    method: "PATCH",
    url: "/accounts/a1/notifications",
    payload: { level: "vip" }
  });
  assert.equal(level.json().notificationLevel, "vip");
  assert.equal(level.json().notificationsEnabled, true);
  const off = await app.inject({
    method: "PATCH",
    url: "/accounts/a1/notifications",
    payload: { enabled: false }
  });
  assert.equal(off.json().notificationLevel, "off");
  notifications.stop();
});
