import assert from "node:assert/strict";
import test from "node:test";
import Fastify from "fastify";
import type { MailAccount } from "../src/domain/types.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";
import { registerRoutes } from "../src/api/routes.js";

process.env.GOOGLE_OAUTH_CLIENT_ID = "test-client";
const { registerRoutes } = await import("../src/api/routes.js");

async function setup() {
  const now = new Date();
  const account: MailAccount = {
    id: "account-1",
    userId: "demo-user",
    providerId: "naver",
    emailAddress: "user@example.com",
    authMode: "app-password",
    incomingProtocol: "imap",
    encryptedSecretRef: "secret",
    createdAt: now,
    updatedAt: now
  };
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount(account);
  const app = Fastify();
  await registerRoutes(app, { accounts } as never);
  return { app, accounts };
}

test("saves, lists and clears an account signature", async () => {
  const { app, accounts } = await setup();

  const saved = await app.inject({
    method: "PUT",
    url: "/accounts/account-1/signature",
    payload: { signature: "  Kim\nExample Corp  " }
  });
  assert.equal(saved.statusCode, 200);
  assert.equal(saved.json().signature, "Kim\nExample Corp");
  assert.equal(saved.json().encryptedSecretRef, undefined);
  assert.equal((await accounts.getAccount("account-1"))?.signature, "Kim\nExample Corp");

  const listed = await app.inject({ method: "GET", url: "/accounts" });
  assert.equal(listed.json()[0].signature, "Kim\nExample Corp");

  await app.inject({
    method: "PUT",
    url: "/accounts/account-1/signature",
    payload: { signature: "   " }
  });
  assert.equal((await accounts.getAccount("account-1"))?.signature, undefined);
});

test("rejects unknown accounts", async () => {
  const { app } = await setup();
  const response = await app.inject({
    method: "PUT",
    url: "/accounts/missing/signature",
    payload: { signature: "x" }
  });
  assert.equal(response.statusCode, 404);
});

test("signature use for new mail and replies is saved and kept when omitted", async () => {
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1", userId: "demo-user", providerId: "naver", emailAddress: "me@example.com",
    authMode: "app-password", incomingProtocol: "imap", encryptedSecretRef: "s",
    createdAt: new Date(), updatedAt: new Date()
  } as never);
  const app = Fastify();
  await registerRoutes(app, { accounts } as never);
  const first = await app.inject({
    method: "PUT",
    url: "/accounts/a1/signature",
    payload: { signature: "Kim", useForReplies: false }
  });
  assert.deepEqual(first.json().signatureUse, { newMail: true, replies: false });
  const second = await app.inject({
    method: "PUT",
    url: "/accounts/a1/signature",
    payload: { signature: "Kim Hwi" }
  });
  assert.deepEqual(second.json().signatureUse, { newMail: true, replies: false });
});
