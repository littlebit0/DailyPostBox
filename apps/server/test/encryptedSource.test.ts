import assert from "node:assert/strict";
import test from "node:test";
import { Readable } from "node:stream";
import Fastify from "fastify";
import { registerRoutes } from "../src/api/routes.js";
import { InMemoryAccountRepository } from "../src/workers/AccountRepository.js";

// Ciphertext only: the route must pass the source through byte for byte.
const source = 'Content-Type: application/pkcs7-mime; smime-type=enveloped-data; name="smime.p7m"\r\n' +
  "Content-Transfer-Encoding: base64\r\n\r\nMIAGCSqGSIb3DQEHA6CAMIACAQAx\r\n";

async function build(options: {
  encrypted?: "smime" | "openpgp" | null;
  signed?: "smime" | "openpgp" | null;
  source?: string | null;
} = {}) {
  const now = new Date();
  const accounts = new InMemoryAccountRepository();
  await accounts.addAccount({
    id: "a1",
    userId: "demo-user",
    providerId: "naver",
    emailAddress: "u@example.test",
    authMode: "app-password",
    incomingProtocol: "imap",
    encryptedSecretRef: "x",
    syncStatus: "idle",
    createdAt: now,
    updatedAt: now
  });
  await accounts.saveIncomingMessage({
    accountId: "a1",
    providerMessageId: "7",
    mailbox: "INBOX",
    from: "",
    subject: "",
    receivedAt: now,
    hasAttachments: false
  });
  const summaryLookups: (string | undefined)[] = [];
  const sourceReads: string[] = [];
  const app = Fastify();
  await registerRoutes(app, {
    accounts,
    fetchMessageSummary: async (_account: unknown, id: string, mailbox?: string) => {
      summaryLookups.push(mailbox);
      return id === "9"
        ? { accountId: "a1", providerMessageId: "9", mailbox: mailbox ?? "INBOX", from: "", subject: "", receivedAt: now, hasAttachments: false }
        : null;
    },
    fetchMessageContent: async () => ({
      text: "",
      links: [],
      attachments: [],
      security: { signed: options.signed ?? null, encrypted: options.encrypted === undefined ? "smime" : options.encrypted, verified: false }
    }),
    downloadMessageSource: async (_account: unknown, message: { mailbox: string; providerMessageId: string }) => {
      sourceReads.push(`${message.mailbox}/${message.providerMessageId}`);
      const raw = options.source === undefined ? source : options.source;
      return raw === null ? null : {
        filename: "original.eml",
        contentType: "message/rfc822",
        stream: Readable.from([Buffer.from(raw)]),
        close: async () => undefined
      };
    }
  } as never);
  return { app, summaryLookups, sourceReads };
}

const url = "/accounts/a1/messages/7/encrypted-source";

test("encrypted mail: the raw source is passed through unchanged and not cached", async () => {
  const { app, sourceReads } = await build();
  const res = await app.inject({ url, remoteAddress: "127.0.0.1" });
  assert.equal(res.statusCode, 200);
  assert.equal(res.body, source);
  assert.equal(res.headers["content-type"], "message/rfc822");
  assert.equal(res.headers["cache-control"], "no-store");
  assert.deepEqual(sourceReads, ["INBOX/7"]);
});

test("folder mail is found through the mailbox query", async () => {
  const { app, summaryLookups, sourceReads } = await build({ encrypted: "openpgp" });
  const res = await app.inject({
    url: "/accounts/a1/messages/9/encrypted-source?mailbox=Archive",
    remoteAddress: "127.0.0.1"
  });
  assert.equal(res.statusCode, 200);
  assert.deepEqual(summaryLookups, ["Archive"]);
  assert.deepEqual(sourceReads, ["Archive/9"]);
});

test("signed mail's source is served so the app can save the sender's certificate or key", async () => {
  const { app, sourceReads } = await build({ encrypted: null, signed: "smime" });
  const res = await app.inject({ url, remoteAddress: "127.0.0.1" });
  assert.equal(res.statusCode, 200);
  assert.equal(res.headers["cache-control"], "no-store");
  assert.deepEqual(sourceReads, ["INBOX/7"]);
});

test("unencrypted, unsigned mail is refused without reading the source", async () => {
  const { app, sourceReads } = await build({ encrypted: null });
  const res = await app.inject({ url, remoteAddress: "127.0.0.1" });
  assert.equal(res.statusCode, 409);
  assert.deepEqual(sourceReads, []);
});

test("remote callers get 403 like attachments", async () => {
  const { app, sourceReads } = await build();
  const res = await app.inject({ url, remoteAddress: "192.168.0.5" });
  assert.equal(res.statusCode, 403);
  assert.deepEqual(sourceReads, []);
});

test("no source (POP3, gone from the server) is a 404", async () => {
  const { app } = await build({ source: null });
  assert.equal((await app.inject({ url, remoteAddress: "127.0.0.1" })).statusCode, 404);
  assert.equal((await app.inject({
    url: "/accounts/a1/messages/404/encrypted-source",
    remoteAddress: "127.0.0.1"
  })).statusCode, 404);
});
