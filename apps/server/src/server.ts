import { ServerMetrics } from "./metrics/ServerMetrics.js";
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
import { ApnsPushNotifier, unreadBadgeCount } from "./notifications/ApnsPushNotifier.js";
import { NoopPushNotifier } from "./notifications/PushNotifier.js";
import type { PushNotifier } from "./notifications/PushNotifier.js";
import { InMemoryAccountRepository } from "./workers/AccountRepository.js";
import type { AccountRepository } from "./workers/AccountRepository.js";
import { LocalFileAccountRepository } from "./workers/LocalFileAccountRepository.js";
import { SnoozeStore } from "./workers/SnoozeStore.js";
import { notifyWokenMessage } from "./workers/snoozeWake.js";
import { MailSyncWorker } from "./workers/MailSyncWorker.js";
import { createAiSummarizer } from "./ai/AiSummarizer.js";
import { SendQueue } from "./mail/SendQueue.js";
import { registerRoutes } from "./api/routes.js";
import { OAuthAccountFlow } from "./auth/OAuthAccountFlow.js";
import { OAuthTokenRevoker } from "./auth/OAuthTokenRevoker.js";
import { OAuthTokenManager } from "./auth/OAuthTokenManager.js";
import { MailRulesStore, effectiveMessage, stillAlerts } from "./mail/MailRules.js";
import { applyRoleOverrides, targetMailbox } from "./mail/mailboxes.js";
import { answeredInInbox, FollowUpStore } from "./workers/FollowUpStore.js";
import { ScheduledSendStore } from "./mail/ScheduledSendStore.js";
import { CompositePushNotifier, EventStreamNotifier } from "./notifications/EventStreamNotifier.js";
import { FcmPushNotifier, type FcmServiceAccount } from "./notifications/FcmPushNotifier.js";
import { NotificationCenter, accountLevel } from "./notifications/NotificationCenter.js";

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
const metrics = new ServerMetrics();
const events = new EventStreamNotifier();
const push = new CompositePushNotifier([createPushNotifier(), createFcmNotifier(), events]);
const rules = new MailRulesStore(
  localDataPath ? join(dirname(localDataPath), "mail-rules.json") : undefined
);
await rules.load();

const notifications = new NotificationCenter(
  push,
  (userId) => accounts.listPushTargets(userId),
  (accountId) => accounts.getAccount(accountId),
  {
    filePath: localDataPath
      ? join(dirname(localDataPath), "notification-settings.json")
      : undefined,
    // A sender blocked while its alert waited (grouping, quiet hours) stays silent.
    stillAlerts: (message) => stillAlerts(rules.get(), message)
  }
);
await notifications.load();
app.addHook("onClose", async () => notifications.stop());

// A sent mail nobody answered in time: one reminder, through the same push.
const followUps = new FollowUpStore(
  localDataPath ? join(dirname(localDataPath), "follow-ups.json") : undefined,
  async (followUp) => {
    const account = await accounts.getAccount(followUp.accountId);
    // Like snooze reminders: asked for by the user, so only "off" holds it back.
    if (!account || accountLevel(account) === "off") return;
    if (answeredInInbox(await accounts.listInbox(account.userId), followUp)) return;
    await notifications.notifyOne(account.userId, {
      accountId: followUp.accountId,
      providerMessageId: "",
      mailbox: "Sent",
      from: "답장 없음",
      subject: followUp.subject || "(제목 없음)",
      receivedAt: new Date(),
      hasAttachments: false
    });
  }
);
await followUps.load();

const worker = new MailSyncWorker(accounts, imap, pop3, push, {
  rules,
  // A rule's "move": archive/trash resolve through the folder roles, like the
  // move route; the stored copy goes once the server moved it.
  moveMessage: async (account, message, target) => {
    const mailboxes = applyRoleOverrides(await imap.listMailboxes(account), account.mailboxRoles);
    const destination = target === "archive" || target === "trash"
      ? targetMailbox(mailboxes, target)
      : mailboxes.find((item) => item.path === target);
    // No such folder (e.g. no archive role): the caller alerts as for unmoved mail.
    if (!destination || destination.path === message.mailbox) return false;
    await imap.moveMessage(account, message.mailbox, message.providerMessageId, destination.path);
    await accounts.deleteMessage(account.id, message.providerMessageId);
    return true;
  },
  metrics,
  mailbox: "INBOX",
  pop3PollIntervalMs: 60_000,
  imapReconnectBaseDelayMs: 1_000,
  imapReconnectMaxDelayMs: 60_000,
  onStored: (message) => followUps.incoming(message),
  notifications
});

const snoozes = new SnoozeStore(
  localDataPath ? join(dirname(localDataPath), "snoozes.json") : undefined,
  (entry) => notifyWokenMessage({ accounts, notifications, rules }, entry)
);
await snoozes.load();

const scheduled = new ScheduledSendStore(
  localDataPath ? join(dirname(localDataPath), "scheduled-sends.json") : undefined
);
// Graceful restarts wait for a scheduled mail being sent right now.
app.addHook("onClose", async () => scheduled.stop());

const sendQueue = new SendQueue(sender, (error) =>
  app.log.error({ err: error }, "mail send failed")
);
app.addHook("onClose", async () => sendQueue.flush());

await registerRoutes(app, {
  metrics,
  syncActivity: () => worker.activity(),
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
  followUps,
  scheduled,
  events,
  notifications,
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
  findReplies: async (account, mailbox, messageIds) =>
    imap.findReplies(account, mailbox, messageIds),
  moveMessage: async (account, message, destination) =>
    imap.moveMessage(account, message.mailbox, message.providerMessageId, destination),
  deleteMessage: async (account, message) =>
    imap.deleteMessage(account, message.mailbox, message.providerMessageId),
  startAccountSync: async (account) => worker.startAccount(account),
  resumeAccountSync: async (account) => worker.resumeAccount(account),
  stopAccountSync: async (accountId) => worker.stopAccount(accountId),
  updatePolling: async (account) => worker.updatePolling(account)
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
  followUps.stop();
});

// After the routes set the send handler: overdue mail goes out right away.
await scheduled.load();

await app.listen({
  port: env.PORT,
  host: env.HOST
});

for (const signal of ["SIGINT", "SIGTERM"] as const) {
  process.once(signal, () => void app.close().finally(() => process.exit(0)));
}

function createFcmNotifier(): PushNotifier {
  if (!env.FCM_SERVICE_ACCOUNT_PATH) return new NoopPushNotifier();
  try {
    const serviceAccount = JSON.parse(readFileSync(env.FCM_SERVICE_ACCOUNT_PATH, "utf8")) as FcmServiceAccount;
    return new FcmPushNotifier(
      serviceAccount,
      (target) => accounts.deletePushTarget(target),
      undefined,
      undefined,
      undefined,
      unreadForBadge,
      () => {
        metrics.pushDeliveries += 1;
      }
    );
  } catch (error) {
    // Never log the key file's contents.
    app.log.warn({ code: (error as NodeJS.ErrnoException).code }, "FCM_SERVICE_ACCOUNT_PATH is unreadable; Android push is disabled.");
    return new NoopPushNotifier();
  }
}

// Called only after startup, when snoozes exists. Counts what the list
// shows: snoozed mail and blocked senders' mail are hidden there. The rules
// are read once: get() clones them.
async function unreadForBadge(userId: string): Promise<number> {
  const messages = await accounts.listInbox(userId);
  const settings = rules.get();
  return unreadBadgeCount(messages, (message) =>
    snoozes.isHidden(message.accountId, message.providerMessageId) ||
    effectiveMessage(settings, message) === null);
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
    (target) => accounts.deletePushTarget(target),
    undefined,
    undefined,
    unreadForBadge,
    () => {
      metrics.pushDeliveries += 1;
    }
  );
}
