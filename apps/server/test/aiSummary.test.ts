import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import { createAiSummarizer } from "../src/ai/AiSummarizer.js";
import { registerRoutes } from "../src/api/routes.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";

function mockFetch(status = 200, body: unknown = { content: [{ type: "text", text: "요약 결과" }] }) {
  const calls: { url: string; init: RequestInit }[] = [];
  const fn = (async (url: string, init: RequestInit) => {
    calls.push({ url, init });
    return new Response(JSON.stringify(body), { status });
  }) as unknown as typeof fetch;
  return { fn, calls };
}

async function build(
  summarizer: ReturnType<typeof createAiSummarizer>,
  fetchMessageSummary: (account: unknown, id: string) => Promise<unknown> = async () => null
) {
  const now = new Date();
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "u@example.test",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "x",
    syncStatus: "idle", createdAt: now, updatedAt: now
  });
  await accounts.saveIncomingMessage({
    accountId: "a1", providerMessageId: "m1", mailbox: "INBOX", from: "s@example.test",
    subject: "제목", receivedAt: now, hasAttachments: false
  });
  const app = Fastify();
  await registerRoutes(app, {
    accounts, summarizer, sender: {} as never,
    validateAccount: async () => undefined,
    fetchMessageContent: async () => ({ text: "본문 내용", truncated: false, links: [] }),
    fetchMessageSummary: fetchMessageSummary as never,
    startAccountSync: async () => undefined,
    resumeAccountSync: async () => undefined,
    stopAccountSync: async () => undefined
  });
  return app;
}

test("disabled by default: features false, summary 404, no fetch", async () => {
  const { fn, calls } = mockFetch();
  const app = await build(createAiSummarizer({ enabled: false, apiKey: "k", model: "m" }, fn));
  assert.deepEqual((await app.inject("/features")).json(), { aiSummary: false });
  const res = await app.inject({ method: "POST", url: "/accounts/a1/messages/m1/summary" });
  assert.equal(res.statusCode, 404);
  assert.equal(calls.length, 0);
});

test("enabled without key stays disabled", async () => {
  const app = await build(createAiSummarizer({ enabled: true, model: "m" }, mockFetch().fn));
  assert.deepEqual((await app.inject("/features")).json(), { aiSummary: false });
});

test("enabled: calls Messages API and returns summary", async () => {
  const { fn, calls } = mockFetch();
  const app = await build(createAiSummarizer({ enabled: true, apiKey: "test-key", model: "test-model" }, fn));
  assert.deepEqual((await app.inject("/features")).json(), { aiSummary: true });
  const res = await app.inject({ method: "POST", url: "/accounts/a1/messages/m1/summary" });
  assert.equal(res.statusCode, 200);
  assert.deepEqual(res.json(), { summary: "요약 결과" });
  assert.equal(calls[0].url, "https://api.anthropic.com/v1/messages");
  const headers = calls[0].init.headers as Record<string, string>;
  assert.equal(headers["x-api-key"], "test-key");
  assert.equal(headers["anthropic-version"], "2023-06-01");
  const sent = JSON.parse(calls[0].init.body as string);
  assert.equal(sent.model, "test-model");
  assert.match(sent.messages[0].content, /본문 내용/);
  // Default thinking shares max_tokens; keep room for thinking plus the summary.
  assert.ok(sent.max_tokens >= 4096);
  assert.deepEqual(sent.output_config, { effort: "low" });
});

test("thinking-only response (budget exhausted) returns 502", async () => {
  const body = { content: [{ type: "thinking", thinking: "", signature: "s" }], stop_reason: "max_tokens" };
  const app = await build(createAiSummarizer({ enabled: true, apiKey: "k", model: "m" }, mockFetch(200, body).fn));
  const res = await app.inject({ method: "POST", url: "/accounts/a1/messages/m1/summary" });
  assert.equal(res.statusCode, 502);
});

test("upstream failure returns 502 without leaking details", async () => {
  const app = await build(createAiSummarizer({ enabled: true, apiKey: "k", model: "m" }, mockFetch(500, {}).fn));
  const res = await app.inject({ method: "POST", url: "/accounts/a1/messages/m1/summary" });
  assert.equal(res.statusCode, 502);
  assert.doesNotMatch(res.body, /본문 내용/);
});

test("remote callers get 403 and mail is not sent to the AI service", async () => {
  const { fn, calls } = mockFetch();
  const app = await build(createAiSummarizer({ enabled: true, apiKey: "k", model: "m" }, fn));
  const res = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/m1/summary",
    remoteAddress: "192.168.0.5"
  });
  assert.equal(res.statusCode, 403);
  assert.equal(calls.length, 0);
});

test("summarizes a search-only message via IMAP without importing it", async () => {
  const { fn, calls } = mockFetch();
  const lookups: string[] = [];
  const app = await build(
    createAiSummarizer({ enabled: true, apiKey: "k", model: "m" }, fn),
    async (_account, id) => {
      lookups.push(id);
      return {
        accountId: "a1", providerMessageId: id, mailbox: "INBOX", from: "s@example.test",
        subject: "검색 결과", receivedAt: new Date(), hasAttachments: false
      };
    }
  );
  const res = await app.inject({ method: "POST", url: "/accounts/a1/messages/m9/summary" });
  assert.equal(res.statusCode, 200);
  assert.equal(calls.length, 1);
  // Not imported: a second request still has to look it up on the server.
  await app.inject({ method: "POST", url: "/accounts/a1/messages/m9/summary" });
  assert.deepEqual(lookups, ["m9", "m9"]);
});

test("reply draft sends the intent apart from the untrusted email", async () => {
  const { fn, calls } = mockFetch(200, { content: [{ type: "text", text: "네, 참석하겠습니다." }] });
  const app = await build(createAiSummarizer({ enabled: true, apiKey: "k", model: "m" }, fn));
  const empty = await app.inject({
    method: "POST", url: "/accounts/a1/messages/m1/reply-draft", payload: { intent: "  " }
  });
  assert.equal(empty.statusCode, 400);
  assert.equal(calls.length, 0);

  const res = await app.inject({
    method: "POST", url: "/accounts/a1/messages/m1/reply-draft", payload: { intent: "참석한다고" }
  });
  assert.equal(res.statusCode, 200);
  assert.deepEqual(res.json(), { draft: "네, 참석하겠습니다." });
  const sent = JSON.parse(String(calls[0].init.body)) as { system: string; messages: { content: string }[] };
  assert.match(sent.system, /untrusted/);
  assert.match(sent.messages[0].content, /<email>\nSubject: 제목[\s\S]*본문 내용\n<\/email>\n<intent>\n참석한다고\n<\/intent>/);
});

test("an account with AI turned off never reaches the AI service", async () => {
  const { fn, calls } = mockFetch();
  const app = await build(createAiSummarizer({ enabled: true, apiKey: "k", model: "m" }, fn));
  const off = await app.inject({ method: "PATCH", url: "/accounts/a1/ai", payload: { enabled: false } });
  assert.equal(off.statusCode, 200);
  const account = (await app.inject("/accounts")).json()[0];
  assert.equal(account.aiDisabled, true);
  for (const url of ["/accounts/a1/messages/m1/summary", "/accounts/a1/messages/m1/reply-draft"]) {
    const res = await app.inject({ method: "POST", url, payload: { intent: "ok" } });
    assert.equal(res.statusCode, 403, url);
  }
  assert.equal(calls.length, 0);

  await app.inject({ method: "PATCH", url: "/accounts/a1/ai", payload: { enabled: true } });
  assert.equal((await app.inject("/accounts")).json()[0].aiDisabled, undefined);
  const res = await app.inject({ method: "POST", url: "/accounts/a1/messages/m1/summary" });
  assert.equal(res.statusCode, 200);
});
