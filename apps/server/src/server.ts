import Fastify from "fastify";
import { fileURLToPath } from "node:url";
import { ZodError } from "zod";
import { env } from "./config/env.js";
import { DevelopmentSecretResolver } from "./security/SecretResolver.js";
import { ImapReceiver } from "./mail/ImapReceiver.js";
import { Pop3Receiver } from "./mail/Pop3Receiver.js";
import { SmtpSender } from "./mail/SmtpSender.js";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { ApnsPushNotifier } from "./notifications/ApnsPushNotifier.js";
import { NoopPushNotifier } from "./notifications/PushNotifier.js";
import type { PushNotifier } from "./notifications/PushNotifier.js";
import { InMemoryAccountRepository } from "./workers/AccountRepository.js";
import type { AccountRepository } from "./workers/AccountRepository.js";
import { LocalFileAccountRepository } from "./workers/LocalFileAccountRepository.js";
import { SnoozeStore } from "./workers/SnoozeStore.js";
import { MailSyncWorker } from "./workers/MailSyncWorker.js";
import { createAiSummarizer } from "./ai/AiSummarizer.js";
import { SendQueue } from "./mail/SendQueue.js";
import { registerRoutes } from "./api/routes.js";
import { OAuthAccountFlow } from "./auth/OAuthAccountFlow.js";
import { OAuthTokenRevoker } from "./auth/OAuthTokenRevoker.js";
import { OAuthTokenManager } from "./auth/OAuthTokenManager.js";
import { MailRulesStore } from "./mail/MailRules.js";
import { applyRoleOverrides, targetMailbox } from "./mail/mailboxes.js";

const app = Fastify({
  logger: true
});

// No CORS: the API has no user authentication, so browser pages from other
// origins must not read it. The native app's requests do not need CORS.

const secrets = new DevelopmentSecretResolver();
const localDataPath = env.DATA_FILE_PATH ?? (
  process.env.NODE_ENV === "production"
    ? undefined
    : fileURLToPath(new URL("../.data/local-state.json", import.meta.url))
);
const accounts: AccountRepository = localDataPath
  ? new LocalFileAccountRepository(localDataPath)
  : new InMemoryAccountRepository();
const oauthTokens = new OAuthTokenManager(secrets, accounts);
const tokenRevoker = new OAuthTokenRevoker(secrets);
const imap = new ImapReceiver(secrets, oauthTokens);
const pop3 = new Pop3Receiver();
const sender = new SmtpSender(secrets, oauthTokens);
const push = createPushNotifier();

const rules = new MailRulesStore(
  localDataPath ? join(dirname(localDataPath), "mail-rules.json") : undefined
);
await rules.load();

const worker = new MailSyncWorker(accounts, imap, pop3, push, {
  rules,
  // A rule's "move": archive/trash resolve through the folder roles, like the
  // move route; the stored copy goes once the server moved it.
  moveMessage: async (account, message, target) => {
    const mailboxes = applyRoleOverrides(await imap.listMailboxes(account), account.mailboxRoles);
    const destination = target === "archive" || target === "trash"
      ? targetMailbox(mailboxes, target)
      : mailboxes.find((item) => item.path === target);
    if (!destination || destination.path === message.mailbox) return;
    await imap.moveMessage(account, message.mailbox, message.providerMessageId, destination.path);
    await accounts.deleteMessage(account.id, message.providerMessageId);
  },
  mailbox: "INBOX",
  pop3PollIntervalMs: 60_000,
  imapReconnectBaseDelayMs: 1_000,
  imapReconnectMaxDelayMs: 60_000
});

const snoozes = new SnoozeStore(
  localDataPath ? join(dirname(localDataPath), "snoozes.json") : undefined,
  async (entry) => {
    const message = (await accounts.listInbox("demo-user")).find(
      (item) => item.accountId === entry.accountId &&
        item.providerMessageId === entry.messageKey
    );
    // The message may have been removed since it was snoozed.
    if (!message) return;
    // Respects the per-account notification switch (#63).
    const account = await accounts.getAccount(entry.accountId);
    if (!account || account.notificationsEnabled === false) return;
    await push.notifyNewMessage(await accounts.listPushTargets("demo-user"), message);
  }
);
await snoozes.load();

const sendQueue = new SendQueue(sender, (error) =>
  app.log.error({ err: error }, "mail send failed")
);
app.addHook("onClose", async () => sendQueue.flush());

await registerRoutes(app, {
  summarizer: createAiSummarizer({
    enabled: env.AI_SUMMARY_ENABLED === "true",
    apiKey: env.ANTHROPIC_API_KEY,
    model: env.AI_MODEL
  }),
  sender,
  sendQueue,
  accounts,
  snoozes,
  rules,
  revokeOAuthTokens: (account) => tokenRevoker.revoke(account),
  validateAccount: async (account) => {
    if (account.incomingProtocol === "imap") {
      await imap.testConnection(account);
    } else {
      await pop3.testConnection(account);
    }
    await sender.testConnection(account);
  },
  fetchMessageContent: async (account, message) => {
    const receiver = account.incomingProtocol === "imap" ? imap : pop3;
    return receiver.fetchMessageContent(
      account,
      message.mailbox,
      message.providerMessageId
    );
  },
  setMessageFlags: async (account, message, change) => {
    if (account.incomingProtocol !== "imap") {
      throw Object.assign(
        new Error("Flag sync is only supported for IMAP accounts."),
        { statusCode: 501 }
      );
    }
    await imap.setFlags(account, message.mailbox, message.providerMessageId, change);
  },
  downloadAttachment: async (account, message, part) => {
    const receiver = account.incomingProtocol === "imap" ? imap : pop3;
    return receiver.downloadAttachment(
      account,
      message.mailbox,
      message.providerMessageId,
      part
    );
  },
  downloadMessageSource: async (account, message) => {
    if (account.incomingProtocol !== "imap") return null;
    return imap.downloadMessageSource(account, message.mailbox, message.providerMessageId);
  },
  searchMessages: async (account, query) => imap.search(account, query),
  fetchMessageSummary: async (account, providerMessageId, mailbox = "INBOX") =>
    imap.fetchSummary(account, mailbox, providerMessageId),
  listMailboxes: async (account) => imap.listMailboxes(account),
  listMailboxMessages: async (account, mailbox) => imap.listMessages(account, mailbox),
  moveMessage: async (account, message, destination) =>
    imap.moveMessage(account, message.mailbox, message.providerMessageId, destination),
  deleteMessage: async (account, message) =>
    imap.deleteMessage(account, message.mailbox, message.providerMessageId),
  startAccountSync: async (account) => worker.startAccount(account),
  resumeAccountSync: async (account) => worker.resumeAccount(account),
  stopAccountSync: async (accountId) => worker.stopAccount(accountId)
});

new OAuthAccountFlow({
  accounts,
  validateAccount: async (account) => {
    if (account.incomingProtocol === "imap") {
      await imap.testConnection(account);
    } else {
      await pop3.testConnection(account);
    }
    await sender.testConnection(account);
  },
  startAccountSync: async (account) => worker.startAccount(account),
  stopAccountSync: async (accountId) => worker.stopAccount(accountId)
}).register(app);

app.setErrorHandler((error, _request, reply) => {
  app.log.error(error);
  const fastifyError = error as { statusCode?: number; message?: string };
  const statusCode = error instanceof ZodError
    ? 400
    : typeof fastifyError.statusCode === "number" && fastifyError.statusCode >= 400
      ? fastifyError.statusCode
      : 500;
  const message = error instanceof ZodError
    ? error.issues.map((issue) => issue.message).join(" ")
    : statusCode >= 500
      ? "메일 서버 연결에 실패했습니다. 로그인 방식과 제공자 설정을 확인하세요."
      : fastifyError.message
        ? fastifyError.message
        : "요청을 처리하지 못했습니다.";
  return reply.code(statusCode).send({ error: message });
});

app.addHook("onReady", () => {
  void worker.start().catch((error: unknown) => {
    app.log.error(error, "Failed to start mail sync workers");
  });
});

app.addHook("onClose", async () => {
  await worker.stop();
  snoozes.stop();
});

await app.listen({
  port: env.PORT,
  host: env.HOST
});

for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.once(signal, () => void app.close().finally(() => process.exit(0)));
}

function createPushNotifier(): PushNotifier {
  if (env.PUSH_PROVIDER !== "apns") return new NoopPushNotifier();
  if (!env.APNS_KEY_PATH || !env.APNS_KEY_ID || !env.APNS_TEAM_ID) {
    app.log.warn("PUSH_PROVIDER=apns needs APNS_KEY_PATH, APNS_KEY_ID and APNS_TEAM_ID; push is disabled.");
    return new NoopPushNotifier();
  }
  return new ApnsPushNotifier(
    {
      privateKeyPem: readFileSync(env.APNS_KEY_PATH, "utf8"),
      keyId: env.APNS_KEY_ID,
      teamId: env.APNS_TEAM_ID,
      topic: env.APNS_TOPIC,
      production: env.APNS_PRODUCTION === "true"
    },
    (target) => accounts.deletePushTarget(target)
  );
}
