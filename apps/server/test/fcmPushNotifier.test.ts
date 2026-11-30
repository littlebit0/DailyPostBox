import assert from "node:assert/strict";
import test from "node:test";
import { generateKeyPairSync, createPublicKey, verify } from "node:crypto";
import Fastify from "fastify";
import type { IncomingMessageSummary } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import {
  CompositePushNotifier,
  EventStreamNotifier
} from "../src/notifications/EventStreamNotifier.js";
import {
  FcmPushNotifier,
  androidChannelId,
  fcmMessage,
  fcmSummaryMessage,
  signServiceAccountJwt
} from "../src/notifications/FcmPushNotifier.js";
import type { PushNotifier, PushTarget } from "../src/notifications/PushNotifier.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";

const { privateKey } = generateKeyPairSync("rsa", { modulusLength: 2048 });
const serviceAccount = {
  project_id: "demo-project",
  client_email: "push@demo-project.iam.gserviceaccount.com",
  private_key: privateKey.export({ type: "pkcs8", format: "pem" }).toString()
};
const message: IncomingMessageSummary = {
  accountId: "a1",
  providerMessageId: "42",
  mailbox: "INBOX",
  from: "boss@example.com",
  subject: "Plan",
  receivedAt: new Date(0),
  hasAttachments: false
};
const android: PushTarget = { userId: "demo-user", platform: "android", deviceToken: "token-android-1" };
const mac: PushTarget = { userId: "demo-user", platform: "macos", deviceToken: "token-mac" };

function fakeFetch(answers: Array<{ status: number; body?: unknown }>) {
  const calls: Array<{ url: string; body: string; headers: Record<string, string> }> = [];
  const impl = async (url: string, init: { body: string; headers: Record<string, string> }) => {
    calls.push({ url, body: init.body, headers: init.headers });
    if (url.includes("oauth2")) {
      return { status: 200, json: async () => ({ access_token: "access-1", expires_in: 3600 }) };
    }
    const answer = answers.shift() ?? { status: 200 };
    return { status: answer.status, json: async () => answer.body ?? {} };
  };
  return { impl, calls };
}

test("the service account JWT is signed with RS256 for the FCM scope", () => {
  const jwt = signServiceAccountJwt(
    privateKey,
    serviceAccount.client_email,
    1_000
  );
  const [header, claims, signature] = jwt.split(".");
  assert.deepEqual(JSON.parse(Buffer.from(header, "base64url").toString()), { alg: "RS256", typ: "JWT" });
  const body = JSON.parse(Buffer.from(claims, "base64url").toString());
  assert.equal(body.scope, "https://www.googleapis.com/auth/firebase.messaging");
  assert.equal(body.exp - body.iat, 3600);
  assert.equal(
    verify("sha256", Buffer.from(`${header}.${claims}`), createPublicKey(privateKey), Buffer.from(signature, "base64url")),
    true
  );
});

test("only Android targets are sent, with the message id for tap-to-open", async () => {
  const { impl, calls } = fakeFetch([{ status: 200 }]);
  const notifier = new FcmPushNotifier(serviceAccount, async () => undefined, impl as never, async () => undefined);
  await notifier.notifyNewMessage([android, mac], message);
  const sends = calls.filter((call) => call.url.includes("messages:send"));
  assert.equal(sends.length, 1);
  assert.match(sends[0].url, /projects\/demo-project\/messages:send/);
  assert.equal(sends[0].headers.authorization, "Bearer access-1");
  const sent = JSON.parse(sends[0].body);
  assert.equal(sent.message.token, "token-android-1");
  assert.deepEqual(sent.message.data, { accountId: "a1", providerMessageId: "42" });
  assert.equal(sent.message.android.notification.channel_id, androidChannelId("a1"));
});

test("an unregistered token is removed; a malformed request is not", async () => {
  const removed: string[] = [];
  const remove = async (target: PushTarget) => {
    removed.push(target.deviceToken);
  };
  const gone = fakeFetch([{ status: 404, body: { error: { status: "NOT_FOUND", details: [{ errorCode: "UNREGISTERED" }] } } }]);
  await new FcmPushNotifier(serviceAccount, remove, gone.impl as never, async () => undefined)
    .notifyNewMessage([android], message);
  assert.deepEqual(removed, ["token-android-1"]);

  const bad = fakeFetch([{ status: 400, body: { error: { status: "INVALID_ARGUMENT" } } }]);
  await new FcmPushNotifier(serviceAccount, remove, bad.impl as never, async () => undefined)
    .notifyNewMessage([android], message);
  assert.deepEqual(removed, ["token-android-1"]);
});

test("server errors are retried a bounded number of times", async () => {
  const { impl, calls } = fakeFetch([{ status: 503 }, { status: 503 }, { status: 503 }, { status: 200 }]);
  await new FcmPushNotifier(serviceAccount, async () => undefined, impl as never, async () => undefined)
    .notifyNewMessage([android], message);
  assert.equal(calls.filter((call) => call.url.includes("messages:send")).length, 3);
});

test("long subjects are cut so the payload stays small", () => {
  const long = fcmMessage("t", { ...message, subject: "가".repeat(2000) });
  assert.equal(long.message.notification.body.length, 500);
});

test("one failing notifier does not stop the others", async () => {
  const seen: string[] = [];
  const failing: PushNotifier = {
    notifyNewMessage: async () => { throw new Error("down"); },
    notifySummary: async () => { throw new Error("down"); }
  };
  const working: PushNotifier = {
    notifyNewMessage: async (_t, item) => { seen.push(item.providerMessageId); },
    notifySummary: async (_t, summary) => { seen.push(`summary ${summary.count}`); }
  };
  const composite = new CompositePushNotifier([failing, working]);
  await composite.notifyNewMessage([], message);
  await composite.notifySummary([], { accountId: "a1", emailAddress: "me@example.com", count: 3, afterQuiet: true });
  assert.deepEqual(seen, ["42", "summary 3"]);
});

test("running apps receive new-mail events over SSE, local only", async () => {
  const events = new EventStreamNotifier();
  const app = Fastify();
  await registerRoutes(app, {
    accounts: new InMemoryAccountRepository(),
    snoozes: new SnoozeStore(undefined, () => undefined),
    events
  } as never);
  const remote = await app.inject({ url: "/events", remoteAddress: "203.0.113.5" });
  assert.equal(remote.statusCode, 403);

  await app.listen({ port: 0, host: "127.0.0.1" });
  try {
    const { port } = app.server.address() as { port: number };
    const controller = new AbortController();
    const response = await fetch(`http://127.0.0.1:${port}/events`, { signal: controller.signal });
    assert.equal(response.headers.get("content-type"), "text/event-stream");
    const reader = response.body!.getReader();
    await reader.read(); // ": connected"
    assert.equal(events.subscriberCount, 1);
    await events.notifyNewMessage([], message);
    const chunk = new TextDecoder().decode((await reader.read()).value);
    assert.match(chunk, /^event: new-mail\ndata: /);
    assert.equal(JSON.parse(chunk.split("data: ")[1]).providerMessageId, "42");
    controller.abort();
    await new Promise((resolve) => setTimeout(resolve, 50));
    assert.equal(events.subscriberCount, 0);
  } finally {
    await app.close();
  }
});

test("server shutdown ends open event streams instead of waiting for clients", async () => {
  const events = new EventStreamNotifier();
  const app = Fastify();
  await registerRoutes(app, {
    accounts: new InMemoryAccountRepository(),
    snoozes: new SnoozeStore(undefined, () => undefined),
    events
  } as never);
  await app.listen({ port: 0, host: "127.0.0.1" });
  const { port } = app.server.address() as { port: number };
  const response = await fetch(`http://127.0.0.1:${port}/events`);
  const reader = response.body!.getReader();
  await reader.read();
  const closed = await Promise.race([
    app.close().then(() => "closed"),
    new Promise((resolve) => setTimeout(() => resolve("timeout"), 2_000))
  ]);
  assert.equal(closed, "closed");
  assert.equal(events.subscriberCount, 0);
});

test("Android and Windows alerts follow the preview setting and send summaries", async () => {
  const hidden = fcmMessage("t", message, { preview: false }).message.notification;
  assert.deepEqual(hidden, { title: "새 메일", body: "새 메일이 도착했습니다" });

  const { impl, calls } = fakeFetch([{ status: 200 }]);
  const notifier = new FcmPushNotifier(serviceAccount, async () => undefined, impl as never, async () => undefined);
  await notifier.notifySummary([android, mac], {
    accountId: "a1", emailAddress: "me@example.com", count: 3, afterQuiet: true
  });
  const sends = calls.filter((call) => call.url.includes("messages:send"));
  assert.equal(sends.length, 1);
  const sent = JSON.parse(sends[0].body).message;
  assert.equal(sent.notification.body, "me@example.com에 새 메일 3통");
  assert.deepEqual(sent.data, { accountId: "a1" });

  const events = new EventStreamNotifier();
  const seen: Array<{ from: string; subject: string; providerMessageId: string }> = [];
  events.subscribe((event) => seen.push(event));
  await events.notifyNewMessage([], message, { preview: false });
  await events.notifySummary([], { accountId: "a1", emailAddress: "me@example.com", count: 2, afterQuiet: false });
  assert.deepEqual(seen.map((e) => [e.from, e.subject, e.providerMessageId]), [
    ["새 메일", "새 메일이 도착했습니다", "42"],
    ["새 메일", "me@example.com에 새 메일 2통", ""]
  ]);
});

test("the unread count rides along for the Android widget, counted once per user", async () => {
  const { impl, calls } = fakeFetch([{ status: 200 }, { status: 200 }]);
  const counted: string[] = [];
  const notifier = new FcmPushNotifier(
    serviceAccount, async () => undefined, impl as never, async () => undefined, undefined,
    async (userId) => {
      counted.push(userId);
      return 4;
    }
  );
  await notifier.notifyNewMessage([android, { ...android, deviceToken: "token-android-2" }], message);
  assert.deepEqual(counted, [android.userId]);
  const sends = calls.filter((call) => call.url.includes("messages:send")).map((call) => JSON.parse(call.body).message.data);
  assert.deepEqual(sends.map((data) => [data.unread, data.preview]), [["4", "1"], ["4", "1"]]);
  // Preview off: the widget gets the count but no sender or subject line.
  assert.deepEqual(fcmMessage("t", message, { preview: false }, 2).message.data.preview, undefined);
  assert.equal(fcmSummaryMessage("t", { accountId: "a1", emailAddress: "me@example.com", count: 2, afterQuiet: false }, 5).message.data.unread, "5");
});
