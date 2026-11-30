import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import type { IncomingMessageSummary, MailAccount } from "../src/domain/types.js";
import { registerRoutes } from "../src/api/routes.js";
import { MailRulesStore, applyRules } from "../src/mail/MailRules.js";
import {
  isPublicAddress,
  postOneClickUnsubscribe,
  publicOnlyLookup
} from "../src/mail/oneClickUnsubscribe.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { SnoozeStore } from "../src/workers/SnoozeStore.js";

test("only public addresses are reachable", () => {
  for (const address of ["127.0.0.1", "10.1.2.3", "172.16.0.1", "192.168.1.1", "169.254.169.254", "100.64.0.1", "0.0.0.0", "::1", "fe80::1", "fd00::1", "::ffff:127.0.0.1", "::ffff:7f00:1", "0:0:0:0:0:ffff:7f00:1", "::ffff:a9fe:a9fe", "224.0.0.1"]) {
    assert.equal(isPublicAddress(address), false, address);
  }
  for (const address of ["8.8.8.8", "142.250.1.1", "2606:4700::1111", "::ffff:808:808"]) {
    assert.equal(isPublicAddress(address), true, address);
  }
});

test("a hostname that resolves to a private address is refused", async () => {
  const fakeLookup = ((_host: string, _options: unknown, callback: (e: null, a: Array<{ address: string; family: number }>) => void) =>
    callback(null, [{ address: "127.0.0.1", family: 4 }])) as never;
  const lookup = publicOnlyLookup(fakeLookup);
  await new Promise<void>((resolve) => {
    (lookup as unknown as (h: string, o: object, cb: (e: NodeJS.ErrnoException | null) => void) => void)(
      "evil.example", {}, (error) => {
        assert.equal(error?.code, "EADDRNOTPUBLIC");
        resolve();
      }
    );
  });
  await assert.rejects(
    postOneClickUnsubscribe("https://evil.example/unsub", { lookup: fakeLookup }),
    /non-public/
  );
});

test("plain http, credentials and private literals are refused before any request", async () => {
  await assert.rejects(postOneClickUnsubscribe("http://list.example/u"), /https/);
  await assert.rejects(postOneClickUnsubscribe("https://user:pw@list.example/u"), /https/);
  await assert.rejects(postOneClickUnsubscribe("https://192.168.0.1/u"), /non-public/);
  await assert.rejects(postOneClickUnsubscribe("https://[::ffff:127.0.0.1]/u"), /non-public/);
});

const message = (extra: Partial<IncomingMessageSummary> = {}): IncomingMessageSummary => ({
  accountId: "a1",
  providerMessageId: "9",
  mailbox: "INBOX",
  from: "News <news@shop.example>",
  subject: "Sale",
  receivedAt: new Date(),
  hasAttachments: false,
  unsubscribe: { url: "https://shop.example/u?id=1", oneClick: true },
  ...extra
});

test("one-click unsubscribes through the server and files later mail away", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "me@example.com",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "s",
    createdAt: new Date(), updatedAt: new Date()
  } as MailAccount);
  await accounts.saveIncomingMessage(message());
  await accounts.saveIncomingMessage(message({ providerMessageId: "10", unsubscribe: { url: "https://x.example/u", oneClick: false } }));
  const rules = new MailRulesStore(undefined);
  const posted: string[] = [];
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    snoozes: new SnoozeStore(undefined, () => undefined),
    rules,
    oneClickUnsubscribe: async (url: string) => {
      posted.push(url);
    }
  } as never);
  const ok = await app.inject({
    method: "POST",
    url: "/accounts/a1/messages/9/unsubscribe/one-click",
    payload: { autoArchive: true }
  });
  assert.equal(ok.statusCode, 202);
  assert.deepEqual(posted, ["https://shop.example/u?id=1"]);
  assert.equal(rules.get().unsubscribed["news@shop.example"].autoArchive, true);
  const later = applyRules(rules.get(), message({ providerMessageId: "11" }), true);
  assert.equal(later.moveTo, "archive");
  // Silenced by the worker once the move really happened (see mailRules tests).

  const noOneClick = await app.inject({ method: "POST", url: "/accounts/a1/messages/10/unsubscribe/one-click" });
  assert.equal(noOneClick.statusCode, 400);
  assert.equal(posted.length, 1);

  const forget = await app.inject({ method: "PUT", url: "/unsubscribed", payload: { address: "news@shop.example", autoArchive: null } });
  assert.equal(forget.json().unsubscribed["news@shop.example"], undefined);
});
