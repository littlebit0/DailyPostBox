import type { ServerMetrics } from "../metrics/ServerMetrics.js";
import type { FastifyInstance, FastifyReply, FastifyRequest } from "fastify";
import { buildInviteReply, inviteAsPublish } from "../mail/calendarInvite.js";
import { randomUUID } from "node:crypto";
import { z } from "zod";
import type { SearchObject } from "imapflow";
import type { MailSender, SendResult } from "../mail/MailSender.js";
import { withThreadInfo } from "../mail/threading.js";
import {
  SendQueue,
  SendQueueFullError,
  defaultUndoDelaySeconds,
  undoDelaySeconds
} from "../mail/SendQueue.js";
import type {
  AttachmentDownload,
  AuthMode,
  IncomingMessageContent,
  IncomingMessageSummary,
  MailAccount,
  MessageFlagChange,
  MailProtocol,
  OutgoingMessageDraft,
  ProviderId
} from "../domain/types.js";
import type { AccountRepository } from "../workers/AccountRepository.js";
import { supportsImapIdle } from "../providers/resolveConnectionSettings.js";
import { suggestContacts } from "../contacts/suggestContacts.js";
import { MAX_INTENT_CHARS, type AiSummarizer } from "../ai/AiSummarizer.js";
import type { RevokeResult } from "../auth/OAuthTokenRevoker.js";
import type { SnoozeStore } from "../workers/SnoozeStore.js";
import { effectiveMessage, senderAddress, type MailRulesStore } from "../mail/MailRules.js";
import { postOneClickUnsubscribe } from "../mail/oneClickUnsubscribe.js";
import { answeredInInbox, maxFollowUpDays, type FollowUpStore } from "../workers/FollowUpStore.js";
import {
  maxScheduleAheadMs,
  maxScheduledPerAccount,
  type ScheduledSend,
  type ScheduledSendStore
} from "../mail/ScheduledSendStore.js";
import type { EventStreamNotifier } from "../notifications/EventStreamNotifier.js";
import { isValidTimeZone, type NotificationCenter } from "../notifications/NotificationCenter.js";
import { sanitizeHtml } from "../mail/safeHtml.js";
import { replyFields } from "../mail/replyRecipients.js";
import { hasEarlierMail, spoofWarnings } from "../mail/senderSpoofing.js";
import {
  applyRoleOverrides,
  targetMailbox,
  type MailboxInfo
} from "../mail/mailboxes.js";

const inboxMailbox = "INBOX";
// Which mailbox a message route refers to; missing means the stored INBOX.
const mailboxQuery = z.object({ mailbox: z.string().min(1).max(1000).optional() });
const mailboxRoleNames = ["sent", "drafts", "trash", "junk", "archive"] as const;
import {
  maxForwardedBytes,
  resolveForwardedAttachments,
  selectForwardedAttachments
} from "../mail/forwarding.js";
import { providerRegistry } from "../providers/providerRegistry.js";
import { checkDeviceSecuredMail } from "../mail/deviceSecuredMail.js";
import {
  applySyncFailure,
  isAuthenticationFailure
} from "../mail/authenticationFailure.js";
import {
  SearchQueryError,
  parseSearchQuery,
  toImapSearch,
  isBadCharsetError
} from "../mail/searchQuery.js";

const sendSchema = z.object({
  accountId: z.string(),
  to: z.array(z.string().email()).min(1),
  cc: z.array(z.string().email()).optional(),
  bcc: z.array(z.string().email()).optional(),
  subject: z.string().default(""),
  html: z.string().optional(),
  text: z.string().optional(),
  delaySeconds: z
    .number()
    .refine((value) => (undoDelaySeconds as readonly number[]).includes(value), {
      message: `delaySeconds must be one of ${undoDelaySeconds.join(", ")}`
    })
    .default(defaultUndoDelaySeconds),
  inReplyTo: z.string().regex(/^<[^<>\s]+>$/).optional(),
  references: z.array(z.string().regex(/^<[^<>\s]+>$/)).optional(),
  // Same key = same mail: a retry after a lost response must not send twice.
  idempotencyKey: z.string().min(8).max(100).optional(),
  // Remind me after this many days if nobody answers.
  followUpDays: z.number().int().min(1).max(maxFollowUpDays).optional(),
  forwardOf: z.object({
    messageId: z.string().min(1),
    parts: z.array(z.string().regex(/^\d+(\.\d+)*$/)).max(50),
    includeOriginal: z.boolean().optional(),
    mailbox: z.string().min(1).max(1000).optional()
  }).refine((value) => value.parts.length > 0 || value.includeOriginal === true, {
    message: "Nothing to forward"
  }).optional(),
  // Files picked in the composer, base64 encoded in the request body.
  attachments: z.array(z.object({
    filename: z.string().min(1).max(255),
    contentType: z.string().min(1).max(255).default("application/octet-stream"),
    data: z.string().regex(/^[A-Za-z0-9+/]*={0,2}$/, "attachment data must be base64")
  })).max(20).optional()
});

// A message signed and/or encrypted on the device. to/cc/bcc are the SMTP
// envelope (Bcc is not in the raw headers); subject and the reply fields are
// the outer headers' plain values, for reply-later and follow-up bookkeeping.
const maxRawMessageBytes = 36 * 1024 * 1024;
const sendRawSchema = sendSchema
  .omit({ html: true, text: true, forwardOf: true, attachments: true })
  .extend({ raw: z.string().min(1).regex(/^[A-Za-z0-9+/]*={0,2}$/, "raw must be base64") });

const pushTokenSchema = z.object({
  platform: z.enum(["ios", "android", "macos", "windows", "web"]),
  token: z.string().min(1)
});

const accountSchema = z.object({
  providerId: z.enum(["gmail", "outlook", "naver", "daum", "custom"]),
  emailAddress: z.string().email(),
  displayName: z.string().optional(),
  authMode: z.enum(["oauth2", "password", "app-password"]),
  incomingProtocol: z.enum(["imap", "pop3"]),
  secret: z.string().min(1),
  initialSync: z.object({
    includePreviousMessages: z.boolean(),
    limit: z.union([z.number().int().positive(), z.literal("all")])
  }).default({
    includePreviousMessages: true,
    limit: 100
  }),
  connectionOverride: z.object({
    incoming: z.object({
      host: z.string().min(1),
      port: z.number().int().positive(),
      secure: z.boolean(),
      supportsIdle: z.boolean().optional()
    }).optional(),
    outgoing: z.object({
      host: z.string().min(1),
      port: z.number().int().positive(),
      secure: z.boolean()
    }).optional()
  }).optional()
}).superRefine((account, context) => {
  const provider = providerRegistry[account.providerId];
  if (!provider.authModes.includes(account.authMode)) {
    context.addIssue({
      code: z.ZodIssueCode.custom,
      path: ["authMode"],
      message: `${provider.displayName} does not support ${account.authMode} authentication.`
    });
  }
  // The custom provider has no default host to fall back on.
  if (account.providerId === "custom" &&
    (!account.connectionOverride?.incoming || !account.connectionOverride.outgoing)) {
    context.addIssue({
      code: z.ZodIssueCode.custom,
      path: ["connectionOverride"],
      message: "사용자 지정 메일 서버는 수신(IMAP)·발신(SMTP) 서버 주소와 포트가 필요합니다."
    });
  }
});

const demoUserId = "demo-user";

// shortcut: no real auth yet (issue #20), so mail search, the IMAP fallback
// and attachment downloads require a loopback peer, a loopback Host (blocks
// DNS rebinding) and no Origin header (browsers send one, the native client
// does not), unless their opt-out flag is "true".
function isLocalMailRequest(
  request: FastifyRequest,
  optOutFlag: "ALLOW_REMOTE_MAIL_SEARCH" | "ALLOW_REMOTE_MAIL_ACCESS"
): boolean {
  if (process.env[optOutFlag] === "true") return true;
  const host = (request.headers.host ?? "").replace(/:\d+$/, "").toLowerCase();
  return ["127.0.0.1", "::1", "::ffff:127.0.0.1"].includes(request.ip) &&
    ["127.0.0.1", "localhost", "[::1]"].includes(host) &&
    request.headers.origin === undefined;
}

function canReadUnstoredMail(request: FastifyRequest): boolean {
  return isLocalMailRequest(request, "ALLOW_REMOTE_MAIL_SEARCH");
}

function canReadAttachments(request: FastifyRequest): boolean {
  return isLocalMailRequest(request, "ALLOW_REMOTE_MAIL_ACCESS");
}

export async function registerRoutes(
  app: FastifyInstance,
  deps: {
    revokeOAuthTokens?: (account: MailAccount) => Promise<RevokeResult>;
    /** How saved passwords and tokens are kept; only the development store exists so far. */
    credentialStorage?: "development" | "encrypted";
    sender: MailSender;
    sendQueue?: SendQueue;
    accounts: AccountRepository;
    snoozes: SnoozeStore;
    /** Screening, sender decisions and rules; missing in older tests. */
    rules?: MailRulesStore;
    /** One-click unsubscribe POST; tests replace the network call. */
    oneClickUnsubscribe?: (url: string) => Promise<unknown>;
    /** Reply-later marks and no-reply follow-ups; missing in older tests. */
    followUps?: FollowUpStore;
    /** Mail to send at a chosen time; missing in tests that do not schedule. */
    scheduled?: ScheduledSendStore;
    /** Live alerts for running apps without a push service (Windows). */
    events?: EventStreamNotifier;
    /** Missing in tests that do not cover notification rules. */
    notifications?: NotificationCenter;
    validateAccount: (account: MailAccount) => Promise<void>;
    fetchMessageContent: (
      account: MailAccount,
      message: IncomingMessageSummary
    ) => Promise<IncomingMessageContent>;
    setMessageFlags: (
      account: MailAccount,
      message: IncomingMessageSummary,
      change: MessageFlagChange
    ) => Promise<void>;
    downloadAttachment: (
      account: MailAccount,
      message: IncomingMessageSummary,
      part: string
    ) => Promise<AttachmentDownload | null>;
    /** Whole raw message (RFC 822 source), for forwarding it as an attachment or device-side decryption. */
    downloadMessageSource: (
      account: MailAccount,
      message: IncomingMessageSummary
    ) => Promise<AttachmentDownload | null>;
    searchMessages: (
      account: MailAccount,
      query: SearchObject
    ) => Promise<IncomingMessageSummary[]>;
    fetchMessageSummary: (
      account: MailAccount,
      providerMessageId: string,
      mailbox?: string
    ) => Promise<IncomingMessageSummary | null>;
    listMailboxes: (account: MailAccount) => Promise<MailboxInfo[]>;
    listMailboxMessages: (
      account: MailAccount,
      mailbox: string
    ) => Promise<IncomingMessageSummary[]>;
    /** Resolves to the message's UID in the destination, if the server says. */
    moveMessage: (
      account: MailAccount,
      message: IncomingMessageSummary,
      destination: string
    ) => Promise<string | undefined>;
    deleteMessage: (account: MailAccount, message: IncomingMessageSummary) => Promise<void>;
    /** The user's replies to [messageIds] in [mailbox] (Sent); read live. */
    findReplies?: (
      account: MailAccount,
      mailbox: string,
      messageIds: string[]
    ) => Promise<IncomingMessageSummary[]>;
    startAccountSync: (account: MailAccount) => Promise<void>;
    resumeAccountSync: (account: MailAccount) => Promise<void>;
    stopAccountSync: (accountId: string) => Promise<void>;
    /** Applies a changed poll interval to a running polling timer. */
    updatePolling?: (account: MailAccount) => Promise<void>;
    summarizer?: AiSummarizer;
    metrics?: ServerMetrics;
    /** Live IMAP watchers and polled accounts, from the sync worker. */
    syncActivity?: () => { watching: number; polling: number };
  }
): Promise<void> {
  // Messages synced before unsubscribe parsing have no value yet; the UID
  // cursor never refetches them, so fill it from the detail fetch once.
  async function backfillUnsubscribe(
    message: IncomingMessageSummary,
    content: IncomingMessageContent
  ): Promise<IncomingMessageSummary> {
    if (message.unsubscribe !== undefined || content.unsubscribe === undefined) {
      return message;
    }
    const updated = { ...message, unsubscribe: content.unsubscribe };
    // A move or reconcile may have dropped it while the body loaded; saving would restore it.
    const stillStored = (await deps.accounts.listInbox(demoUserId)).some(
      (item) => item.accountId === message.accountId &&
        item.providerMessageId === message.providerMessageId
    );
    if (stillStored) await deps.accounts.saveIncomingMessage(updated);
    return updated;
  }
  // Hides pending snoozes and floats woken messages to the top.
  // Blocked senders are hidden; later sender decisions override what was
  // decided when the mail arrived (category, screening).
  const applyDecisions = (messages: IncomingMessageSummary[]) => {
    const settings = deps.rules?.get();
    if (!settings) return messages;
    return messages.flatMap((message) => {
      const shown = effectiveMessage(settings, message);
      return shown ? [shown] : [];
    });
  };
  const visibleMessages = (messages: IncomingMessageSummary[]) => applyDecisions(messages)
    .filter((message) => !deps.snoozes.isHidden(message.accountId, message.providerMessageId))
    .sort((a, b) =>
      deps.snoozes.sortTime(b.accountId, b.providerMessageId, b.receivedAt) -
      deps.snoozes.sortTime(a.accountId, a.providerMessageId, a.receivedAt)
    );
  // Mail from this address received before this one.
  async function knownSender(message: IncomingMessageSummary): Promise<boolean> {
    return hasEarlierMail(message, await deps.accounts.listInbox(demoUserId));
  }

  // IMAP results lack what arrival decided (screening, rule category): the
  // stored copy has it, or for mail a rule moved away, the record by Message-ID.
  async function withArrivalState(account: MailAccount, messages: IncomingMessageSummary[]) {
    const stored = await deps.accounts.listInbox(demoUserId);
    return messages.map((message) => {
      const copy = stored.find((item) => item.accountId === account.id &&
        item.mailbox === message.mailbox && item.providerMessageId === message.providerMessageId) ??
        deps.rules?.movedState(account.id, message.messageId);
      return copy ? { ...message, category: copy.category, screening: copy.screening } : message;
    });
  }
  // Stored INBOX mail first; other mailboxes and search results are read live
  // from IMAP behind the search gate and never imported.
  const findMessage = (
    request: FastifyRequest,
    account: MailAccount,
    messageId: string,
    mailbox?: string
  ) => lookupMessage(account, messageId, canReadUnstoredMail(request), mailbox);
  // allowUnstored: the caller passed the local-only gate for mail not in the store.
  async function lookupMessage(
    account: MailAccount,
    messageId: string,
    allowUnstored: boolean,
    mailbox?: string
  ): Promise<{ message: IncomingMessageSummary; stored: boolean } | null> {
    if (mailbox === undefined || mailbox === inboxMailbox) {
      const stored = (await deps.accounts.listInbox(demoUserId)).find(
        (item) => item.accountId === account.id && item.providerMessageId === messageId
      );
      if (stored) return { message: stored, stored: true };
    }
    if (account.incomingProtocol !== "imap" || !allowUnstored) return null;
    const fetched = await deps.fetchMessageSummary(account, messageId, mailbox ?? inboxMailbox);
    return fetched ? { message: fetched, stored: false } : null;
  }
  const accountMailboxes = async (account: MailAccount) =>
    applyRoleOverrides(await deps.listMailboxes(account), account.mailboxRoles);
  const sendQueue =
    deps.sendQueue ??
    new SendQueue(deps.sender, (error) => app.log.error({ err: error }, "mail send failed"));

  app.get("/health", async () => ({ ok: true }));

  // Cost estimate inputs (issue #49): counts and memory only, this device only.
  app.get("/metrics", async (request, reply) => {
    if (!isLocalMailRequest(request, "ALLOW_REMOTE_MAIL_ACCESS")) {
      return reply.code(403).send({ error: "Metrics are only available locally." });
    }
    const accounts = (await deps.accounts.listActiveAccounts()).length;
    const memory = process.memoryUsage();
    const metrics = deps.metrics;
    return {
      uptimeSeconds: Math.round(process.uptime()),
      memory: { rssBytes: memory.rss, heapUsedBytes: memory.heapUsed },
      accounts,
      imap: {
        ...(deps.syncActivity?.() ?? { watching: 0, polling: 0 }),
        connects: metrics?.imapConnects ?? 0,
        reconnects: metrics?.imapReconnects ?? 0
      },
      newMailNotifications: metrics?.newMailNotifications ?? 0,
      pushDeliveries: metrics?.pushDeliveries ?? 0,
      aiCalls: metrics?.aiCalls ?? 0,
      sends: metrics?.sends ?? 0
    };
  });

  app.get("/features", async () => ({ aiSummary: deps.summarizer?.enabled ?? false }));

  app.get("/providers", async () => {
    return Object.values(providerRegistry).map((provider) => ({
      id: provider.id,
      displayName: provider.displayName,
      authModes: provider.authModes,
      incoming: provider.incoming,
      outgoing: provider.outgoing,
      supportsOAuth: Boolean(provider.oauth)
    }));
  });

  app.get("/accounts", async () => {
    const accounts = await deps.accounts.listActiveAccounts();
    return accounts
      .filter((account) => account.userId === demoUserId)
      .map((account) => {
        const { encryptedSecretRef: _secret, ...publicAccount } = account;
        // How mail actually arrives (override > measured CAPABILITY > registry).
        return { ...publicAccount, receiveMode: supportsImapIdle(account) ? "idle" : "poll" };
      });
  });

  app.post("/accounts", async (request, reply) => {
    const body = accountSchema.parse(request.body);
    const now = new Date();
    const account: MailAccount = {
      id: randomUUID(),
      userId: demoUserId,
      providerId: body.providerId as ProviderId,
      emailAddress: body.emailAddress,
      displayName: body.displayName,
      authMode: body.authMode as AuthMode,
      incomingProtocol: body.incomingProtocol as MailProtocol,
      encryptedSecretRef: body.secret,
      syncStatus: "validating",
      initialSync: body.initialSync,
      connectionOverride: body.connectionOverride,
      createdAt: now,
      updatedAt: now
    };

    await deps.validateAccount(account);
    account.syncStatus = "syncing";
    await deps.accounts.addAccount(account);
    void deps.startAccountSync(account);

    const { encryptedSecretRef: _secret, ...publicAccount } = account;
    return reply.code(201).send(publicAccount);
  });

  app.post("/accounts/validate", async (request) => {
    const body = accountSchema.parse(request.body);
    const now = new Date();
    const account: MailAccount = {
      id: "validation-preview",
      userId: demoUserId,
      providerId: body.providerId as ProviderId,
      emailAddress: body.emailAddress,
      displayName: body.displayName,
      authMode: body.authMode as AuthMode,
      incomingProtocol: body.incomingProtocol as MailProtocol,
      encryptedSecretRef: body.secret,
      syncStatus: "validating",
      initialSync: body.initialSync,
      connectionOverride: body.connectionOverride,
      createdAt: now,
      updatedAt: now
    };

    await deps.validateAccount(account);
    return { ok: true };
  });

  app.delete("/accounts/:id", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const account = await deps.accounts.getAccount(params.id);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    await deps.stopAccountSync(params.id);
    const revoke = deps.revokeOAuthTokens
      ? await deps.revokeOAuthTokens(account)
      : "skipped";
    await deps.accounts.deleteAccount(params.id);
    await deps.snoozes.removeAccount(params.id);
    sendQueue.removeAccount(params.id);
    await deps.rules?.removeAccount(params.id);
    await deps.followUps?.removeAccount(params.id);
    await deps.scheduled?.removeAccount(params.id);
    await deps.notifications?.forgetAccount(params.id);
    return { revoke };
  });

  // What the server keeps for one account, counted from the stores
  // themselves so the "my data" screen matches what is really there.
  app.get("/accounts/:id/stored-data", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const account = await deps.accounts.getAccount(params.id);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    const [messages, recipients] = await Promise.all([
      deps.accounts.listInbox(demoUserId),
      deps.accounts.listSentRecipients(demoUserId)
    ]);
    return {
      credential: account.authMode,
      credentialStorage: deps.credentialStorage ?? "development",
      // Summaries only: bodies and attachments are fetched from the mail
      // server when opened and not kept.
      storedMessages: messages.filter((message) => message.accountId === account.id).length,
      storedFields: ["from", "subject", "snippet", "receivedAt", "flags", "threadHeaders", "unsubscribe"],
      bodiesStored: false,
      sentRecipients: recipients.filter((item) => item.accountId === account.id).length,
      snoozes: deps.snoozes.countAccount(account.id),
      queuedSends: sendQueue.countAccount(account.id),
      // Kept in full (recipients, subject, text) until sent or cancelled.
      scheduledSends: deps.scheduled?.countFor(account.id) ?? 0,
      replyLaterMarks: deps.followUps?.listMarks(new Set([account.id])).length ?? 0,
      // Recipients and subject of sent mail awaiting an answer.
      followUps: deps.followUps?.listFollowUps(new Set([account.id])).length ?? 0,
      // Sent to the AI provider only when the user asks for a summary or a
      // reply draft, and never for an account with AI turned off.
      aiSummary: (deps.summarizer?.enabled ?? false) && !account.aiDisabled,
      retention: "until_account_deleted"
    };
  });

  app.put("/accounts/:id/signature", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const body = z.object({
      signature: z.string().max(2000),
      useForNew: z.boolean().optional(),
      useForReplies: z.boolean().optional()
    }).parse(request.body);
    const account = await deps.accounts.getAccount(params.id);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }

    const signature = body.signature.trim();
    account.signature = signature || undefined;
    if (body.useForNew !== undefined || body.useForReplies !== undefined) {
      account.signatureUse = {
        newMail: body.useForNew ?? account.signatureUse?.newMail ?? true,
        replies: body.useForReplies ?? account.signatureUse?.replies ?? true
      };
    }
    account.updatedAt = new Date();
    await deps.accounts.updateAccount(account);

    const { encryptedSecretRef: _secret, ...publicAccount } = account;
    return publicAccount;
  });

  // How often a server without IDLE is checked.
  app.patch("/accounts/:id/polling", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const { minutes } = z.object({
      minutes: z.union([z.literal(1), z.literal(5), z.literal(15)])
    }).parse(request.body);
    const account = await deps.accounts.getAccount(params.id);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    account.pollIntervalMinutes = minutes;
    account.updatedAt = new Date();
    await deps.accounts.updateAccount(account);
    await deps.updatePolling?.(account);
    const { encryptedSecretRef: _secret, ...publicAccount } = account;
    return publicAccount;
  });

  app.patch("/accounts/:id/notifications", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const body = z.object({
      enabled: z.boolean().optional(),
      level: z.enum(["all", "vip", "off"]).optional()
    }).refine((value) => value.enabled !== undefined || value.level !== undefined, {
      message: "enabled or level is required."
    }).parse(request.body);
    const account = await deps.accounts.getAccount(params.id);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }

    // The old switch maps onto the level; both stay consistent for older clients.
    const level = body.level ?? (body.enabled ? "all" : "off");
    account.notificationLevel = level;
    account.notificationsEnabled = level !== "off";
    account.updatedAt = new Date();
    await deps.accounts.updateAccount(account);

    const { encryptedSecretRef: _secret, ...publicAccount } = account;
    return publicAccount;
  });

  app.post("/accounts/:id/validate", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const account = await deps.accounts.getAccount(params.id);

    if (!account) {
      return reply.code(404).send({ error: "Account not found" });
    }

    account.syncStatus = "validating";
    account.syncError = undefined;
    account.syncErrorCode = undefined;
    await deps.accounts.updateAccount(account);

    try {
      await deps.validateAccount(account);
      account.syncStatus = "idle";
      account.updatedAt = new Date();
      await deps.accounts.updateAccount(account);
      // An authentication failure stops the watcher; a passing check must
      // start it again or the account looks healthy but receives no mail.
      void deps.resumeAccountSync(account);
    } catch (error) {
      applySyncFailure(account, error);
      account.updatedAt = new Date();
      await deps.accounts.updateAccount(account);
      throw error;
    }

    const { encryptedSecretRef: _secret, ...publicAccount } = account;
    return publicAccount;
  });

  // Replaces a password or app password while keeping the account's stored
  // mail and settings. The old secret stays if the new one fails to connect.
  app.put("/accounts/:id/credentials", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const body = z.object({ secret: z.string().min(1) }).parse(request.body);
    const account = await deps.accounts.getAccount(params.id);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    if (account.authMode === "oauth2") {
      return reply.code(400).send({
        error: "브라우저 로그인 계정은 브라우저에서 다시 로그인하세요."
      });
    }

    try {
      await deps.validateAccount({ ...account, encryptedSecretRef: body.secret });
    } catch (error) {
      if (isAuthenticationFailure(error)) {
        return reply.code(400).send({
          error: credentialFailureMessage(account, error)
        });
      }
      throw error;
    }

    await deps.stopAccountSync(account.id);
    account.encryptedSecretRef = body.secret;
    account.syncStatus = "syncing";
    account.syncError = undefined;
    account.syncErrorCode = undefined;
    account.updatedAt = new Date();
    await deps.accounts.updateAccount(account);
    void deps.startAccountSync(account);

    const { encryptedSecretRef: _secret, ...publicAccount } = account;
    return publicAccount;
  });

  app.post("/accounts/:id/sync", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const account = await deps.accounts.getAccount(params.id);

    if (!account) {
      return reply.code(404).send({ error: "Account not found" });
    }

    account.syncStatus = "syncing";
    account.syncError = undefined;
    account.syncErrorCode = undefined;
    await deps.accounts.updateAccount(account);
    void deps.startAccountSync(account);

    const { encryptedSecretRef: _secret, ...publicAccount } = account;
    return publicAccount;
  });

  app.get("/accounts/:id/messages", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const account = await deps.accounts.getAccount(params.id);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }

    const messages = await deps.accounts.listInbox(demoUserId);
    return withThreadInfo(
      visibleMessages(messages.filter((message) => message.accountId === params.id))
    ).map((message) => ({
        ...message,
        id: message.providerMessageId,
        receivedAt: message.receivedAt.toISOString(),
        ...flagState(message)
      }));
  });

  app.get("/accounts/:id/threads/:threadId", async (request, reply) => {
    const params = z.object({ id: z.string(), threadId: z.string() })
      .parse(request.params);
    const account = await deps.accounts.getAccount(params.id);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }

    // The screening tab opens the whole conversation; other lists leave screening mail out.
    const { screening } = z.object({ screening: z.literal("true").optional() }).parse(request.query);
    const messages = await deps.accounts.listInbox(demoUserId);
    const inThread = withThreadInfo(
      visibleMessages(messages.filter((message) => message.accountId === params.id))
    ).filter((message) => message.threadId === params.threadId &&
      (screening !== undefined || !message.screening));
    const sent = inThread.length > 0
      ? await sentReplies(request, account, inThread, params.threadId)
      : [];
    return [...inThread, ...sent]
      .sort((a, b) => a.receivedAt.getTime() - b.receivedAt.getTime())
      .map((message) => ({
        ...message,
        id: message.providerMessageId,
        receivedAt: message.receivedAt.toISOString(),
        ...flagState(message)
      }));
  });

  // The user's own replies live in Sent, which is not stored: read them live
  // (behind the search gate) and keep those that belong to this conversation.
  async function sentReplies(
    request: FastifyRequest,
    account: MailAccount,
    thread: IncomingMessageSummary[],
    threadId: string
  ) {
    if (!deps.findReplies || account.incomingProtocol !== "imap" ||
      !canReadUnstoredMail(request)) return [];
    try {
      const sentFolder = (await accountMailboxes(account)).find((item) => item.role === "sent");
      if (!sentFolder) return [];
      const known = new Set(thread.map((item) => item.messageId).filter(Boolean));
      // Newest first, so a cap on the search keeps the latest messages (the
      // ones a recent reply answers).
      const newestIds = [...thread]
        .sort((a, b) => b.receivedAt.getTime() - a.receivedAt.getTime())
        .map((item) => item.messageId)
        .filter((id): id is string => Boolean(id));
      const replies = await deps.findReplies(account, sentFolder.path, newestIds);
      // Threaded together with the stored mail, so a reply that only names
      // its parent (In-Reply-To) still finds the conversation's root.
      return withThreadInfo([...thread, ...replies]).filter((item) =>
        item.mailbox === sentFolder.path &&
        item.threadId === threadId &&
        !(item.messageId && known.has(item.messageId))
      );
    } catch (error) {
      // The stored conversation still shows; only the replies are missing.
      request.log.warn({ code: (error as NodeJS.ErrnoException).code }, "sent replies unavailable");
      return [];
    }
  }

  const hhmm = z.string().regex(/^([01]\d|2[0-3]):[0-5]\d$/, "use HH:MM");
  const notificationSettingsSchema = z.object({
    // Accepted for compatibility but ignored; see PUT below.
    vips: z.array(z.string().max(320)).max(500).optional(),
    quietHours: z.object({
      start: hhmm,
      end: hhmm,
      timeZone: z.string().max(64).refine(isValidTimeZone, "unknown time zone"),
      weekends: z.boolean()
    }).nullable(),
    showPreview: z.boolean()
  });

  app.get("/notification-settings", async (_request, reply) => {
    if (!deps.notifications) return reply.code(404).send({ error: "Not available" });
    return deps.notifications.getSettings();
  });

  // VIPs change only through /vips: a stale list from another device must
  // not undo a VIP added meanwhile.
  app.put("/notification-settings", async (request, reply) => {
    if (!deps.notifications) return reply.code(404).send({ error: "Not available" });
    const { vips: _ignored, ...rest } = notificationSettingsSchema.parse(request.body);
    return deps.notifications.updateSettings({
      ...rest,
      vips: deps.notifications.getSettings().vips
    });
  });

  // VIPs are added from a message, so one address at a time avoids
  // overwriting a list another device changed meanwhile.
  app.post("/notification-settings/vips", async (request, reply) => {
    if (!deps.notifications) return reply.code(404).send({ error: "Not available" });
    const { address, vip } = z.object({
      address: z.string().min(3).max(320),
      vip: z.boolean()
    }).parse(request.body);
    const settings = deps.notifications.getSettings();
    const normalized = address.trim().toLowerCase();
    const vips = settings.vips.filter((item) => item !== normalized);
    if (vip) vips.push(normalized);
    return deps.notifications.updateSettings({ ...settings, vips });
  });

  app.get("/accounts/:id/mailboxes", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const account = await deps.accounts.getAccount(params.id);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    if (account.incomingProtocol !== "imap") {
      return reply.code(400).send({ error: "Mailboxes need an IMAP account." });
    }
    return accountMailboxes(account);
  });

  // Mail outside INBOX is not stored, so this reads the server like search does.
  app.get("/accounts/:id/mailboxes/messages", async (request, reply) => {
    if (!canReadUnstoredMail(request)) {
      return reply.code(403).send({ error: "Other mailboxes are only available locally." });
    }
    const params = z.object({ id: z.string() }).parse(request.params);
    const { mailbox } = z.object({ mailbox: z.string().min(1).max(1000) }).parse(request.query);
    const account = await deps.accounts.getAccount(params.id);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    if (account.incomingProtocol !== "imap") {
      return reply.code(400).send({ error: "Mailboxes need an IMAP account." });
    }
    if (!(await deps.listMailboxes(account)).some((item) => item.path === mailbox)) {
      return reply.code(404).send({ error: "Mailbox not found" });
    }
    const messages = await withArrivalState(account, await deps.listMailboxMessages(account, mailbox));
    return applyDecisions(messages).map((message) => ({
      ...message,
      id: message.providerMessageId,
      receivedAt: message.receivedAt.toISOString(),
      ...flagState(message)
    }));
  });

  // Fixes a wrong folder guess, e.g. a server without SPECIAL-USE.
  app.put("/accounts/:id/mailbox-roles", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const body = z.object({
      role: z.enum(mailboxRoleNames),
      mailbox: z.string().min(1).max(1000).nullable()
    }).parse(request.body);
    const account = await deps.accounts.getAccount(params.id);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    if (account.incomingProtocol !== "imap") {
      return reply.code(400).send({ error: "Mailboxes need an IMAP account." });
    }
    const roles = { ...account.mailboxRoles };
    // A folder has one role; drop any other role already pointing at it.
    for (const role of mailboxRoleNames) {
      if (body.mailbox !== null && roles[role] === body.mailbox) delete roles[role];
    }
    if (body.mailbox === null) {
      delete roles[body.role];
    } else {
      const mailboxes = await deps.listMailboxes(account);
      if (body.mailbox.toUpperCase() === inboxMailbox ||
        !mailboxes.some((item) => item.path === body.mailbox)) {
        return reply.code(400).send({ error: "Mailbox not found" });
      }
      roles[body.role] = body.mailbox;
    }
    account.mailboxRoles = Object.keys(roles).length > 0 ? roles : undefined;
    account.updatedAt = new Date();
    await deps.accounts.updateAccount(account);
    return accountMailboxes(account);
  });

  const ruleSchema = z.object({
    id: z.string().max(64).default(""),
    field: z.enum(["from", "subject"]),
    contains: z.string().trim().min(1).max(200),
    category: z.enum(["person", "notification", "newsletter"]).optional(),
    markRead: z.boolean().optional(),
    moveTo: z.string().min(1).max(1000).optional()
  }).refine((rule) => rule.category || rule.markRead || rule.moveTo, {
    message: "A rule needs at least one action."
  });

  app.get("/mail-rules", async (_request, reply) => {
    if (!deps.rules) return reply.code(404).send({ error: "Not available" });
    return deps.rules.get();
  });

  app.put("/mail-rules", async (request, reply) => {
    if (!deps.rules) return reply.code(404).send({ error: "Not available" });
    const body = z.object({
      screening: z.boolean().optional(),
      muteNewsletters: z.boolean().optional(),
      rules: z.array(ruleSchema).max(100).optional()
    }).parse(request.body);
    return deps.rules.update(body);
  });

  // Allow, block or classify one sender; null forgets the decision.
  app.put("/senders", async (request, reply) => {
    if (!deps.rules) return reply.code(404).send({ error: "Not available" });
    const body = z.object({
      address: z.string().min(3).max(320),
      decision: z.enum(["allow", "block", "person", "notification", "newsletter"]).nullable()
    }).parse(request.body);
    return deps.rules.decide(body.address, body.decision);
  });

  app.get("/accounts/:id/search", async (request, reply) => {
    if (!canReadUnstoredMail(request)) {
      return reply.code(403).send({ error: "Search is only available locally." });
    }
    const params = z.object({ id: z.string() }).parse(request.params);
    const { q } = z.object({ q: z.string().max(500) }).parse(request.query);
    const account = await deps.accounts.getAccount(params.id);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    if (account.incomingProtocol !== "imap") {
      return reply.code(400).send({ error: "Search needs an IMAP account." });
    }

    let query: SearchObject;
    try {
      query = toImapSearch(parseSearchQuery(q), { gmail: account.providerId === "gmail" });
    } catch (error) {
      if (error instanceof SearchQueryError) {
        return reply.code(400).send({ error: error.message });
      }
      throw error;
    }

    let messages: IncomingMessageSummary[];
    try {
      messages = await deps.searchMessages(account, query);
    } catch (error) {
      if (isBadCharsetError(error)) {
        return reply.code(400).send({
          error: "This mail server cannot search non-English text.",
          code: "bad_charset"
        });
      }
      throw error;
    }
    return applyDecisions(await withArrivalState(account, messages))
      .filter((message) => !deps.snoozes.isHidden(message.accountId, message.providerMessageId))
      .map((message) => ({
      ...message,
      id: message.providerMessageId,
      receivedAt: message.receivedAt.toISOString()
    }));
  });

  app.get("/accounts/:accountId/messages/:messageId", async (request, reply) => {
    const params = z.object({
      accountId: z.string(),
      messageId: z.string()
    }).parse(request.params);
    const account = await deps.accounts.getAccount(params.accountId);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }

    const { mailbox } = mailboxQuery.parse(request.query);
    // Search results and other mailboxes can point at mail that was never imported.
    const found = await findMessage(request, account, params.messageId, mailbox);
    if (!found) {
      return reply.code(404).send({ error: "Message not found" });
    }

    const content = await deps.fetchMessageContent(account, found.message);
    // Only stored mail is backfilled; saving a search-only result would import it.
    const message = found.stored
      ? await backfillUnsubscribe(found.message, content)
      : found.message;

    return {
      ...message,
      id: message.providerMessageId,
      receivedAt: message.receivedAt.toISOString(),
      ...flagState(message),
      // account.uidValidity belongs to INBOX; other folders are not tracked.
      uidValidity: mailbox === undefined || mailbox === inboxMailbox ? account.uidValidity : undefined,
      replyLater: deps.followUps?.isMarked(
        message.accountId,
        message.providerMessageId,
        message.messageId,
        message.mailbox
      ) ?? false,
      body: content.text,
      bodyTruncated: content.truncated,
      bodyLinks: content.links,
      invite: content.invite ?? null,
      security: content.security,
      authenticationFailures: content.authenticationFailures ?? [],
      spoofWarnings: spoofWarnings(
        content.thread?.fromName,
        message.from.split(",")[0] ?? "",
        await knownSender(message)
      ),
      attachments: content.attachments,
      // Original recipients for the forward header summary.
      to: content.thread?.to ?? [],
      cc: content.thread?.cc ?? [],
      ...replyFields(message, content, account),
      ...safeHtmlFields(content, request.query)
    };
  });

  // A stored message and its invite source, or the reply to send instead.
  async function storedInvite(
    params: { accountId: string; messageId: string },
    request: FastifyRequest,
    reply: FastifyReply
  ) {
    const account = await deps.accounts.getAccount(params.accountId);
    if (!account || account.userId !== demoUserId) {
      reply.code(404).send({ error: "Account not found" });
      return null;
    }
    // Like the detail route: other folders and search results are read from
    // IMAP (behind the same local gate) and not saved; a folder UID is not an INBOX one.
    const { mailbox } = mailboxQuery.parse(request.query);
    const message = (await findMessage(request, account, params.messageId, mailbox))?.message;
    if (!message) {
      reply.code(404).send({ error: "Message not found" });
      return null;
    }
    const source = (await deps.fetchMessageContent(account, message)).inviteSource;
    if (!source) {
      reply.code(404).send({ error: "No invite in this message" });
      return null;
    }
    return { account, message, source };
  }

  // Answers a meeting request with an iTIP REPLY mailed to the organizer.
  app.post("/accounts/:accountId/messages/:messageId/invite-reply", async (request, reply) => {
    const params = z.object({ accountId: z.string(), messageId: z.string() }).parse(request.params);
    const parsed = z.object({ response: z.enum(["accepted", "tentative", "declined"]) }).safeParse(request.body);
    if (!parsed.success) return reply.code(400).send({ error: "response must be accepted, tentative or declined" });
    const body = parsed.data;
    const found = await storedInvite(params, request, reply);
    if (!found) return reply;
    const { account, message, source } = found;
    const answer = buildInviteReply(source, account.emailAddress, body.response);
    if (!answer) {
      return reply.code(422).send({ error: "This invite cannot be answered" });
    }
    const label = { accepted: "Accepted", tentative: "Tentative", declined: "Declined" }[body.response];
    try {
      await deps.sender.send(account, {
        accountId: account.id,
        to: [answer.organizer],
        subject: `${label}: ${answer.summary || message.subject}`,
        text: `${account.emailAddress} ${label.toLowerCase()} this invitation.`,
        calendarReply: answer.ics,
        ...(message.messageId ? { inReplyTo: message.messageId, references: message.references ?? [] } : {})
      });
      if (deps.metrics) deps.metrics.sends += 1;
    } catch (error) {
      request.log.warn({ err: error }, "invite reply failed");
      return reply.code(502).send({ error: "The reply could not be sent" });
    }
    return { response: body.response };
  });

  // The invite as a plain event for the device calendar; adding it sends nothing.
  app.get("/accounts/:accountId/messages/:messageId/invite.ics", async (request, reply) => {
    if (!canReadAttachments(request)) {
      return reply.code(403).send({ error: "Invites are only available locally." });
    }
    const params = z.object({ accountId: z.string(), messageId: z.string() }).parse(request.params);
    const found = await storedInvite(params, request, reply);
    if (!found) return reply;
    return reply
      .header("content-type", "text/calendar; charset=utf-8")
      .header("content-disposition", 'attachment; filename="invite.ics"')
      .send(inviteAsPublish(found.source));
  });

  app.post("/accounts/:accountId/messages/:messageId/flags", async (request, reply) => {
    const params = z.object({
      accountId: z.string(),
      messageId: z.string()
    }).parse(request.params);
    const { uidValidity, ...change } = z.object({
      seen: z.boolean().optional(),
      flagged: z.boolean().optional(),
      // INBOX UIDVALIDITY the client saw (offline replays): a renumbered
      // inbox may have given this UID to another mail.
      uidValidity: z.string().max(40).optional()
    }).refine((value) => value.seen !== undefined || value.flagged !== undefined, {
      message: "seen or flagged is required."
    }).parse(request.body);
    const account = await deps.accounts.getAccount(params.accountId);

    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    const { mailbox } = mailboxQuery.parse(request.query);
    const inInbox = mailbox === undefined || mailbox === inboxMailbox;
    if (inInbox && uidValidity !== undefined && uidValidity !== account.uidValidity) {
      return reply.code(409).send({ error: "The mailbox changed; this message may be another one.", code: "uid_validity_changed" });
    }
    const found = await findMessage(request, account, params.messageId, mailbox);
    if (!found) {
      return reply.code(404).send({ error: "Message not found" });
    }
    const { message } = found;

    // Server first: the local copy only changes once the mail server accepted it.
    await deps.setMessageFlags(account, message, change);
    if (found.stored) {
      await deps.accounts.updateMessageFlags(
        params.accountId,
        params.messageId,
        change
      );
    }
    return flagState({ ...message, ...change });
  });

  // Archive, trash and move go to the mail server first; the stored copy is
  // dropped only after the server accepted it. Permanent delete is only
  // offered inside the trash, so a wrong folder guess never destroys mail.
  app.post("/accounts/:accountId/messages/:messageId/move", async (request, reply) => {
    const params = z.object({
      accountId: z.string(),
      messageId: z.string()
    }).parse(request.params);
    const body = z.discriminatedUnion("action", [
      z.object({ action: z.literal("archive") }),
      z.object({ action: z.literal("trash") }),
      z.object({ action: z.literal("delete") }),
      z.object({ action: z.literal("move"), destination: z.string().min(1).max(1000) })
    ]).parse(request.body);
    const account = await deps.accounts.getAccount(params.accountId);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    if (account.incomingProtocol !== "imap") {
      return reply.code(501).send({ error: "Moving mail needs an IMAP account." });
    }
    const { mailbox } = mailboxQuery.parse(request.query);
    const found = await findMessage(request, account, params.messageId, mailbox);
    if (!found) {
      return reply.code(404).send({ error: "Message not found" });
    }
    const { message } = found;
    const mailboxes = await accountMailboxes(account);
    const source = mailboxes.find((item) => item.path === message.mailbox);

    let destination: MailboxInfo | undefined;
    if (body.action === "delete") {
      if (source?.role !== "trash") {
        return reply.code(400).send({
          error: "Permanent delete is only allowed in the trash.",
          code: "not_in_trash"
        });
      }
      await deps.deleteMessage(account, message);
    } else {
      destination = body.action === "move"
        ? mailboxes.find((item) => item.path === body.destination)
        : targetMailbox(mailboxes, body.action);
      if (!destination) {
        return reply.code(409).send({
          error: body.action === "move" ? "Mailbox not found" : `No ${body.action} mailbox`,
          code: "no_mailbox"
        });
      }
      if (destination.path === message.mailbox) {
        return reply.code(400).send({ error: "The message is already there.", code: "same_mailbox" });
      }
      const newUid = await deps.moveMessage(account, message, destination.path);
      // Mail the user moved back to INBOX is stored now: the sync's
      // "skip older mail" rule would otherwise drop it for good.
      if (destination.path.toUpperCase() === inboxMailbox && newUid) {
        try {
          const summary = await deps.fetchMessageSummary(account, newUid, destination.path);
          // The move record keeps what arrival decided (category, screening).
          if (summary) await deps.accounts.saveIncomingMessage((await withArrivalState(account, [summary]))[0]);
        } catch (error) {
          // The move itself succeeded; the next sync may still pick it up.
          request.log.warn({ code: (error as NodeJS.ErrnoException).code }, "moved mail not stored");
        }
      }
    }

    if (found.stored) {
      // Other-folder lists read the category and screening from this record.
      if (destination) await deps.rules?.rememberMoved(account.id, message);
      await deps.accounts.deleteMessage(account.id, message.providerMessageId);
      await deps.snoozes.cancel(account.id, message.providerMessageId);
    }
    return { mailbox: destination?.path ?? null };
  });

  // The message an AI request is about, or null after sending the refusal.
  async function aiMessage(request: FastifyRequest, reply: FastifyReply) {
    const summarizer = deps.summarizer;
    if (!summarizer?.enabled) {
      reply.code(404).send({ error: "AI summary is not enabled" });
      return null;
    }
    // Sends mail content to an external API, so it shares the attachment loopback gate.
    if (!canReadAttachments(request)) {
      reply.code(403).send({ error: "AI summary is only available locally." });
      return null;
    }
    const params = z.object({
      accountId: z.string(),
      messageId: z.string()
    }).parse(request.params);
    const account = await deps.accounts.getAccount(params.accountId);
    if (!account || account.userId !== demoUserId) {
      reply.code(404).send({ error: "Account not found" });
      return null;
    }
    if (account.aiDisabled) {
      reply.code(403).send({ error: "AI features are turned off for this account." });
      return null;
    }
    const { mailbox } = mailboxQuery.parse(request.query);
    // Search-only results are read from IMAP like the detail route, never imported.
    const message = (await findMessage(request, account, params.messageId, mailbox))?.message;
    if (!message) {
      reply.code(404).send({ error: "Message not found" });
      return null;
    }
    const content = await deps.fetchMessageContent(account, message);
    return { summarizer, input: { subject: message.subject, from: message.from, body: content.text } };
  }

  app.post("/accounts/:accountId/messages/:messageId/summary", async (request, reply) => {
    const found = await aiMessage(request, reply);
    if (!found) return reply;
    try {
      if (deps.metrics) deps.metrics.aiCalls += 1;
      return { summary: await found.summarizer.summarize(found.input) };
    } catch {
      return reply.code(502).send({ error: "요약을 만들지 못했습니다. 잠시 후 다시 시도하세요." });
    }
  });

  app.post("/accounts/:accountId/messages/:messageId/reply-draft", async (request, reply) => {
    const body = z.object({ intent: z.string().trim().min(1).max(MAX_INTENT_CHARS) }).safeParse(request.body);
    if (!body.success) {
      return reply.code(400).send({ error: `intent must be 1-${MAX_INTENT_CHARS} characters` });
    }
    const found = await aiMessage(request, reply);
    if (!found) return reply;
    try {
      if (deps.metrics) deps.metrics.aiCalls += 1;
      return { draft: await found.summarizer.draftReply({ ...found.input, intent: body.data.intent }) };
    } catch {
      return reply.code(502).send({ error: "답장 초안을 만들지 못했습니다. 잠시 후 다시 시도하세요." });
    }
  });

  app.patch("/accounts/:id/ai", async (request, reply) => {
    const params = z.object({ id: z.string() }).parse(request.params);
    const body = z.object({ enabled: z.boolean() }).parse(request.body);
    const account = await deps.accounts.getAccount(params.id);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    account.aiDisabled = !body.enabled || undefined;
    account.updatedAt = new Date();
    await deps.accounts.updateAccount(account);
    return { enabled: body.enabled };
  });

  app.get(
    "/accounts/:accountId/messages/:messageId/attachments/:part",
    async (request, reply) => {
      if (!canReadAttachments(request)) {
        return reply.code(403).send({ error: "Attachments are only available locally." });
      }
      const params = z.object({
        accountId: z.string(),
        messageId: z.string(),
        part: z.string().regex(/^\d+(\.\d+)*$/)
      }).parse(request.params);
      const account = await deps.accounts.getAccount(params.accountId);

      if (!account || account.userId !== demoUserId) {
        return reply.code(404).send({ error: "Account not found" });
      }

      const { mailbox } = mailboxQuery.parse(request.query);
      // Search results can point at mail that was never imported; this route
      // is already local-only, and canReadUnstoredMail keeps the search gate.
      const message = (await findMessage(request, account, params.messageId, mailbox))?.message;
      if (!message) {
        return reply.code(404).send({ error: "Message not found" });
      }

      const download = await deps.downloadAttachment(
        account,
        message,
        params.part
      );
      if (!download) {
        return reply.code(404).send({ error: "Attachment not found" });
      }

      const closeOnce = () => void download.close();
      reply.raw.once("close", closeOnce);
      download.stream.once("error", closeOnce);
      download.stream.once("end", closeOnce);
      return reply
        .header("Content-Type", download.contentType)
        .header(
          "Content-Disposition",
          `attachment; filename*=UTF-8''${encodeURIComponent(download.filename)}`
        )
        .send(download.stream);
    }
  );

  // Encrypted mail (S/MIME enveloped-data, PGP/MIME) as its raw source for
  // the device to decrypt with its own key: streamed through untouched, never
  // decrypted, stored or logged here. Same local gate as attachments, since
  // the source also carries them.
  app.get(
    "/accounts/:accountId/messages/:messageId/encrypted-source",
    async (request, reply) => {
      if (!canReadAttachments(request)) {
        return reply.code(403).send({ error: "Encrypted mail is only available locally." });
      }
      const params = z.object({ accountId: z.string(), messageId: z.string() }).parse(request.params);
      const account = await deps.accounts.getAccount(params.accountId);
      if (!account || account.userId !== demoUserId) {
        return reply.code(404).send({ error: "Account not found" });
      }
      const { mailbox } = mailboxQuery.parse(request.query);
      const message = (await findMessage(request, account, params.messageId, mailbox))?.message;
      if (!message) {
        return reply.code(404).send({ error: "Message not found" });
      }
      // Encrypted mail to decrypt, or signed mail to save the sender's
      // certificate or key from; plain mail has a readable body route already.
      const security = (await deps.fetchMessageContent(account, message)).security;
      if (!security.encrypted && !security.signed) {
        return reply.code(409).send({ error: "Message is not encrypted or signed" });
      }
      const download = await deps.downloadMessageSource(account, message);
      if (!download) {
        return reply.code(404).send({ error: "Message source not available" });
      }
      const closeOnce = () => void download.close();
      reply.raw.once("close", closeOnce);
      download.stream.once("error", closeOnce);
      download.stream.once("end", closeOnce);
      return reply
        .header("Content-Type", "message/rfc822")
        .header("Cache-Control", "no-store")
        .send(download.stream);
    }
  );

  app.get("/mail/inbox", async () => {
    const messages = await deps.accounts.listInbox(demoUserId);
    return visibleMessages(messages).map((message) => ({
      ...message,
      id: message.providerMessageId,
      receivedAt: message.receivedAt.toISOString(),
      ...flagState(message)
    }));
  });

  // Suggestions come from addresses the user sent to, so keep them local like other mail data.
  app.get("/contacts/suggest", async (request, reply) => {
    if (!canReadAttachments(request)) {
      return reply.code(403).send({ error: "Contact suggestions are only available locally." });
    }
    const { q } = z.object({ q: z.string().default("") }).parse(request.query);
    return suggestContacts(await deps.accounts.listSentRecipients(demoUserId), q);
  });

  const userAccountIds = async () => new Set(
    (await deps.accounts.listActiveAccounts())
      .filter((item) => item.userId === demoUserId)
      .map((item) => item.id)
  );

  // "Reply later" only marks the message inside DailyPostBox.
  app.post("/accounts/:accountId/messages/:messageId/reply-later", async (request, reply) => {
    if (!deps.followUps) return reply.code(404).send({ error: "Not available" });
    const params = z.object({ accountId: z.string(), messageId: z.string() }).parse(request.params);
    const account = await deps.accounts.getAccount(params.accountId);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    const { mailbox } = mailboxQuery.parse(request.query);
    // Same as the detail view: search results can point at mail never imported.
    const message = (await findMessage(request, account, params.messageId, mailbox))?.message;
    if (!message) return reply.code(404).send({ error: "Message not found" });
    await deps.followUps.mark(message);
    return reply.code(204).send();
  });

  app.delete("/accounts/:accountId/messages/:messageId/reply-later", async (request, reply) => {
    if (!deps.followUps) return reply.code(404).send({ error: "Not available" });
    const params = z.object({ accountId: z.string(), messageId: z.string() }).parse(request.params);
    const { mailbox } = mailboxQuery.parse(request.query);
    await deps.followUps.unmark(params.accountId, params.messageId, mailbox ?? inboxMailbox);
    return reply.code(204).send();
  });

  app.get("/reply-later", async (request, reply) => {
    if (!deps.followUps) return reply.code(404).send({ error: "Not available" });
    const marks = deps.followUps.listMarks(await userAccountIds());
    const messages = await deps.accounts.listInbox(demoUserId);
    const unstored = canReadUnstoredMail(request);
    const found = await Promise.all(marks.map(async (mark) => {
      const matches = (item: IncomingMessageSummary | null | undefined) =>
        item && item.accountId === mark.accountId && item.providerMessageId === mark.providerMessageId &&
          // After a UIDVALIDITY reset the UID may name other mail.
          (mark.messageId === undefined || item.messageId === mark.messageId) ? item : undefined;
      // Stored mail is INBOX only; a UID from another folder names different mail there.
      const stored = mark.mailbox === inboxMailbox ? messages.find((item) => matches(item)) : undefined;
      if (stored || !unstored) return { mark, message: stored };
      // Marked from a search result: read it from the server like the detail view.
      const account = await deps.accounts.getAccount(mark.accountId);
      const fetched = account?.incomingProtocol === "imap"
        ? await deps.fetchMessageSummary(account, mark.providerMessageId, mark.mailbox).catch(() => null)
        : null;
      return { mark, message: matches(fetched) };
    }));
    const settings = deps.rules?.get();
    return found.flatMap(({ mark, message: item }) => {
      // Blocked senders stay hidden here as in every other list.
      const message = item && settings ? effectiveMessage(settings, item) : item;
      // Moved or deleted since: nothing left to answer here.
      return message
        ? [{
            ...message,
            id: message.providerMessageId,
            receivedAt: message.receivedAt.toISOString(),
            markedAt: mark.markedAt,
            ...flagState(message)
          }]
        : [];
    });
  });

  app.get("/follow-ups", async (_request, reply) => {
    if (!deps.followUps) return reply.code(404).send({ error: "Not available" });
    return deps.followUps.listFollowUps(await userAccountIds());
  });

  app.delete("/follow-ups/:id", async (request, reply) => {
    if (!deps.followUps) return reply.code(404).send({ error: "Not available" });
    const { id } = z.object({ id: z.string() }).parse(request.params);
    const own = deps.followUps.listFollowUps(await userAccountIds()).some((item) => item.id === id);
    if (!own) return reply.code(404).send({ error: "Follow-up not found" });
    await deps.followUps.cancelFollowUp(id);
    return reply.code(204).send();
  });

  // Snooze only hides the message inside DailyPostBox; the mail server is untouched.
  app.post("/accounts/:accountId/messages/:messageId/snooze", async (request, reply) => {
    const params = z.object({
      accountId: z.string(),
      messageId: z.string()
    }).parse(request.params);
    const body = z.object({ wakeAt: z.string().datetime({ offset: true }) }).parse(request.body);
    const wakeAt = new Date(body.wakeAt);
    if (wakeAt.getTime() <= Date.now()) {
      return reply.code(400).send({ error: "다시 알림 시각은 현재보다 이후여야 합니다." });
    }
    const messages = await deps.accounts.listInbox(demoUserId);
    const exists = messages.some(
      (item) => item.accountId === params.accountId &&
        item.providerMessageId === params.messageId
    );
    if (!exists) {
      return reply.code(404).send({ error: "Message not found" });
    }
    const entry = await deps.snoozes.snooze(params.accountId, params.messageId, wakeAt);
    return reply.code(200).send({ wakeAt: entry.wakeAt });
  });

  app.delete("/accounts/:accountId/messages/:messageId/snooze", async (request, reply) => {
    const params = z.object({
      accountId: z.string(),
      messageId: z.string()
    }).parse(request.params);
    await deps.snoozes.cancel(params.accountId, params.messageId);
    return reply.code(204).send();
  });

  // maxBytes: what the 25 MB cap leaves after the message's own attachments.
  const forwardPreparer = (account: MailAccount, original: IncomingMessageSummary, maxBytes: number) =>
    (queued: OutgoingMessageDraft) => resolveForwardedAttachments(
      queued,
      (part) => deps.downloadAttachment(account, original, part),
      maxBytes,
      () => deps.downloadMessageSource(account, original)
    );

  /**
   * Validates a forward against the original and fills forwardOf for the
   * failed-send draft. Returns an HTTP error, or the original message.
   */
  async function checkForward(
    request: FastifyRequest,
    account: MailAccount,
    draft: OutgoingMessageDraft,
    maxBytes: number
  ): Promise<{ status: number; error: string } | { original: IncomingMessageSummary }> {
    const forwardOf = draft.forwardOf!;
    // Reads original mail from IMAP, so it shares the attachment gate and account scoping.
    if (!canReadAttachments(request)) {
      return { status: 403, error: "Attachments are only available locally." };
    }
    if (account.userId !== demoUserId) return { status: 404, error: "Account not found" };
    const { messageId, includeOriginal, mailbox } = forwardOf;
    // original.eml already carries every attachment; separate parts would duplicate them.
    const parts = includeOriginal ? [] : forwardOf.parts;
    const original = (await findMessage(request, account, messageId, mailbox))?.message;
    if (!original) return { status: 404, error: "Message not found" };
    const content = await deps.fetchMessageContent(account, original);
    const selected = selectForwardedAttachments(content.attachments, parts, maxBytes);
    if ("error" in selected) return { status: selected.status, error: selected.error };
    draft.forwardOf = { messageId, parts, includeOriginal, mailbox, attachments: selected.attachments };
    return { original };
  }

  const recordRecipients = async (account: MailAccount, accepted: string[], log: FastifyRequest["log"] | undefined) => {
    try {
      await deps.accounts.recordSentRecipients(account.id, accepted, new Date());
    } catch (error) {
      // The mail already went out; a failed contact save must not invite a resend.
      // Log only the error code, never addresses or message content.
      log?.warn({ code: (error as NodeJS.ErrnoException).code }, "Failed to save sent recipients");
    }
  };

  /**
   * After SMTP accepted a mail, sent now or at its scheduled time: clears the
   * reply-later mark, starts the no-reply reminder and remembers recipients.
   * Never throws (the mail is already out).
   */
  const afterSent = async (
    account: MailAccount,
    draft: OutgoingMessageDraft,
    result: SendResult,
    log: FastifyRequest["log"] | undefined
  ) => {
    // Counted when SMTP accepted it, now or at its scheduled time: not for
    // cancelled, refused or failed sends.
    if (deps.metrics) deps.metrics.sends += 1;
    try {
      await deps.followUps?.replied(account.id, draft.inReplyTo);
    } catch (error) {
      // Clearing the "reply later" mark is separate: its failure must not drop the new follow-up.
      log?.warn({ code: (error as NodeJS.ErrnoException).code }, "Failed to clear reply-later mark");
    }
    try {
      const followUpDays = draft.followUpDays;
      // Deleted while the mail was on its way: its data must not come back.
      if (followUpDays && result.providerMessageId && await deps.accounts.getAccount(account.id)) {
        await deps.followUps?.addFollowUp({
          accountId: account.id,
          messageId: result.providerMessageId,
          subject: draft.subject,
          to: draft.to,
          dueAt: new Date(Date.now() + followUpDays * 24 * 60 * 60_000).toISOString()
        });
        // A quick answer may have been synced before SMTP confirmed the send.
        const sentId = result.providerMessageId;
        for (const stored of await deps.accounts.listInbox(demoUserId)) {
          if (answeredInInbox([stored], { accountId: account.id, messageId: sentId })) {
            await deps.followUps?.incoming(stored);
          }
        }
      }
    } catch (error) {
      log?.warn({ code: (error as NodeJS.ErrnoException).code }, "Failed to save follow-up");
    }
    await recordRecipients(account, result.accepted, log);
  };

  // 36 MiB: room for 25 MB of base64 attachments plus the text
  // (Fastify's default is 1 MiB).
  app.post("/mail/send", { bodyLimit: 36 * 1024 * 1024 }, async (request, reply) => {
    const { delaySeconds, idempotencyKey, attachments: uploads, ...parsed } = sendSchema.parse(request.body);
    // followUpDays stays in the draft so a failed send's recovery keeps the reminder.
    const draft = parsed as OutgoingMessageDraft;
    const account = await deps.accounts.getAccount(draft.accountId);

    if (!account) {
      return reply.code(404).send({ error: "Account not found" });
    }

    if (uploads?.length) {
      if (account.userId !== demoUserId) {
        return reply.code(404).send({ error: "Account not found" });
      }
      draft.attachments = uploads.map((item) => {
        const content = Buffer.from(item.data, "base64");
        return {
          filename: item.filename,
          contentType: item.contentType,
          size: content.length,
          content
        };
      });
    }
    const uploadedBytes = (draft.attachments ?? []).reduce((sum, item) => sum + item.size, 0);
    // One cap for everything the message carries (Gmail's 25 MB limit).
    if (uploadedBytes > maxForwardedBytes) {
      return reply.code(413).send({ error: "Attachments are too large", code: "too_large" });
    }

    let prepare: ((queued: OutgoingMessageDraft) => Promise<OutgoingMessageDraft>) | undefined;
    if (draft.forwardOf) {
      const checked = await checkForward(request, account, draft, maxForwardedBytes - uploadedBytes);
      if ("error" in checked) return reply.code(checked.status).send({ error: checked.error });
      prepare = forwardPreparer(account, checked.original, maxForwardedBytes - uploadedBytes);
    }

    const earlier = idempotencyKey ? sendQueue.byKey(account.id, idempotencyKey) : undefined;
    if (earlier) {
      return reply
        .code(202)
        .send({ id: earlier.id, delaySeconds, sendAt: earlier.sendAt.toISOString(), now: new Date().toISOString() });
    }
    let queued: { id: string; sendAt: Date };
    // Only the logger outlives this handler: capturing `request` would keep its
    // body (base64 attachments) alive as long as the queue keeps the entry.
    const log = request.log;
    try {
      queued = sendQueue.enqueue(account, draft, delaySeconds, (result) =>
        afterSent(account, draft, result, log), prepare, idempotencyKey);
    } catch (error) {
      if (error instanceof SendQueueFullError) {
        return reply.code(429).send({ error: "Too many pending sends" });
      }
      throw error;
    }
    return reply
      .code(202)
      .send({ id: queued.id, delaySeconds, sendAt: queued.sendAt.toISOString(),
        // Same clock reading the queue used for sendAt, so sendAt - now is exactly the delay.
        now: new Date(queued.sendAt.getTime() - delaySeconds * 1000).toISOString()
      });
  });

  // Signed/encrypted mail built on the device: queued like /mail/send (undo
  // delay, idempotency key, queue limits, follow-up bookkeeping) but relayed
  // byte for byte. Not schedulable: scheduled mail is stored and edited as
  // fields on the server. The body is never logged.
  // 50 MiB: a 36 MiB message plus its base64 transport in the JSON body.
  app.post("/mail/send-raw", { bodyLimit: 50 * 1024 * 1024 }, async (request, reply) => {
    const { delaySeconds, idempotencyKey, raw: encoded, ...parsed } = sendRawSchema.parse(request.body);
    const account = await deps.accounts.getAccount(parsed.accountId);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    const raw = Buffer.from(encoded, "base64");
    // Signing and encryption base64 the files once more, so the finished
    // message gets more room than the 25 MB of files a plain mail may carry.
    if (raw.length > maxRawMessageBytes) {
      return reply.code(413).send({ error: "Message is too large", code: "too_large" });
    }
    const checked = checkDeviceSecuredMail(raw, account.emailAddress);
    if ("error" in checked) return reply.code(400).send({ error: checked.error, code: "invalid_raw" });
    const earlier = idempotencyKey ? sendQueue.byKey(account.id, idempotencyKey) : undefined;
    if (earlier) {
      return reply
        .code(202)
        .send({ id: earlier.id, delaySeconds, sendAt: earlier.sendAt.toISOString(), now: new Date().toISOString() });
    }
    const draft: OutgoingMessageDraft = { ...parsed, raw, rawMessageId: checked.messageId };
    const log = request.log;
    let queued: { id: string; sendAt: Date };
    try {
      queued = sendQueue.enqueue(account, draft, delaySeconds, (result) =>
        afterSent(account, draft, result, log), undefined, idempotencyKey);
    } catch (error) {
      if (error instanceof SendQueueFullError) {
        return reply.code(429).send({ error: "Too many pending sends" });
      }
      throw error;
    }
    return reply
      .code(202)
      .send({ id: queued.id, delaySeconds, sendAt: queued.sendAt.toISOString(),
        now: new Date(queued.sendAt.getTime() - delaySeconds * 1000).toISOString()
      });
  });

  const scheduled = deps.scheduled;
  if (scheduled) {
    // Sends a due entry through the same path as /mail/send, without the
    // undo delay (the user chose the time). Throws to mark it failed.
    scheduled.onDue = async (entry) => {
      const account = await deps.accounts.getAccount(entry.accountId);
      if (!account) throw new Error("The account was removed.");
      let draft = entry.draft;
      if (draft.forwardOf) {
        // The mailbox was renumbered since scheduling: the stored UID may now
        // be unrelated mail, which must not be forwarded.
        if (draft.forwardOf.uidValidity !== undefined &&
          draft.forwardOf.uidValidity !== account.uidValidity) {
          throw new Error("The original message changed on the server; forward it again.");
        }
        // The forward passed the local-only gate when it was scheduled.
        const original = (await lookupMessage(
          account, draft.forwardOf.messageId, true, draft.forwardOf.mailbox
        ))?.message;
        if (!original) throw new Error("The forwarded message is gone.");
        draft = await forwardPreparer(account, original, maxForwardedBytes)(draft);
      }
      const result = await deps.sender.send(account, draft);
      // The stored draft keeps followUpDays, so the reminder counts from the actual send.
      await afterSent(account, draft, result, app.log);
    };
  }

  const scheduleSchema = sendSchema.omit({ delaySeconds: true }).extend({
    sendAt: z.string().datetime({ offset: true })
  });
  const publicScheduled = (entry: ScheduledSend) => ({
    id: entry.id,
    accountId: entry.accountId,
    to: entry.draft.to,
    cc: entry.draft.cc ?? [],
    subject: entry.draft.subject,
    text: entry.draft.text ?? "",
    inReplyTo: entry.draft.inReplyTo,
    references: entry.draft.references ?? [],
    forwardOf: entry.draft.forwardOf,
    sendAt: entry.sendAt,
    status: entry.status,
    error: entry.error
  });
  const checkSendAt = (value: string): Date | string => {
    const sendAt = new Date(value);
    const now = Date.now();
    if (sendAt.getTime() <= now + 30_000) return "예약 시각은 지금부터 1분 이후여야 합니다.";
    if (sendAt.getTime() > now + maxScheduleAheadMs) return "예약은 1년 안으로만 할 수 있습니다.";
    return sendAt;
  };

  app.post("/mail/schedule", { bodyLimit: 10 * 1024 * 1024 }, async (request, reply) => {
    if (!scheduled) return reply.code(404).send({ error: "Not available" });
    // Device-signed/encrypted mail cannot wait here: scheduled mail is stored
    // and edited as fields, and zod would otherwise drop the raw message silently.
    if ((request.body as { raw?: unknown } | null)?.raw !== undefined) {
      return reply.code(400).send({ error: "Signed or encrypted mail cannot be scheduled", code: "raw_unsupported" });
    }
    const { sendAt: rawSendAt, attachments: uploads, ...parsed } = scheduleSchema.parse(request.body);
    // Scheduled mail is stored without file content; refuse rather than send it without the files.
    if (uploads?.length) {
      return reply.code(400).send({ error: "Attachments cannot be scheduled", code: "attachments_unsupported" });
    }
    const draft = parsed as OutgoingMessageDraft;
    const account = await deps.accounts.getAccount(draft.accountId);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    const sendAt = checkSendAt(rawSendAt);
    if (typeof sendAt === "string") return reply.code(400).send({ error: sendAt });
    if (scheduled.countFor(account.id) >= maxScheduledPerAccount) {
      return reply.code(429).send({ error: "Too many scheduled messages" });
    }
    if (draft.forwardOf) {
      const checked = await checkForward(request, account, draft, maxForwardedBytes);
      if ("error" in checked) return reply.code(checked.status).send({ error: checked.error });
      // account.uidValidity belongs to INBOX; another folder's UIDVALIDITY is not tracked.
      const inInbox = draft.forwardOf.mailbox === undefined || draft.forwardOf.mailbox === inboxMailbox;
      draft.forwardOf = { ...draft.forwardOf, uidValidity: inInbox ? account.uidValidity : undefined };
    }
    const entry = await scheduled.add(account.id, draft, sendAt);
    return reply.code(201).send(publicScheduled(entry));
  });

  app.get("/mail/scheduled", async (_request, reply) => {
    if (!scheduled) return reply.code(404).send({ error: "Not available" });
    const accounts = await deps.accounts.listActiveAccounts();
    const ids = new Set(accounts.filter((item) => item.userId === demoUserId).map((item) => item.id));
    return scheduled.list(ids).map(publicScheduled);
  });

  // New time (also reschedules a failed one) and/or new text; the forward
  // and account stay as scheduled.
  // Edits resend the whole body, so they need the same limit as scheduling.
  app.patch("/mail/scheduled/:id", { bodyLimit: 10 * 1024 * 1024 }, async (request, reply) => {
    if (!scheduled) return reply.code(404).send({ error: "Not available" });
    const { id } = z.object({ id: z.string() }).parse(request.params);
    const body = z.object({
      sendAt: z.string().datetime({ offset: true }).optional(),
      to: z.array(z.string().email()).min(1).optional(),
      cc: z.array(z.string().email()).optional(),
      subject: z.string().optional(),
      text: z.string().optional()
    }).parse(request.body);
    const entry = scheduled.get(id);
    const account = entry && await deps.accounts.getAccount(entry.accountId);
    if (!entry || !account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Scheduled message not found" });
    }
    // A forward sends the original's attachments: changing it (e.g. its
    // recipients) needs the same local-only gate as scheduling it did.
    if (entry.draft.forwardOf && !canReadAttachments(request)) {
      return reply.code(403).send({ error: "Attachments are only available locally." });
    }
    let sendAt: Date | undefined;
    if (body.sendAt) {
      const checked = checkSendAt(body.sendAt);
      if (typeof checked === "string") return reply.code(400).send({ error: checked });
      sendAt = checked;
    }
    const { sendAt: _time, ...fields } = body;
    // New text replaces the whole body: an HTML part from scheduling would
    // still show the old text to recipients.
    const draft = Object.keys(fields).length > 0
      ? { ...entry.draft, ...fields, ...(fields.text !== undefined ? { html: undefined } : {}) }
      : undefined;
    const updated = await scheduled.update(id, { sendAt, draft });
    if (!updated) return reply.code(409).send({ error: "It is being sent now." });
    return publicScheduled(updated);
  });

  app.delete("/mail/scheduled/:id", async (request, reply) => {
    if (!scheduled) return reply.code(404).send({ error: "Not available" });
    const { id } = z.object({ id: z.string() }).parse(request.params);
    const entry = scheduled.get(id);
    const account = entry && await deps.accounts.getAccount(entry.accountId);
    if (!entry || !account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Scheduled message not found" });
    }
    if (!(await scheduled.cancel(id))) {
      return reply.code(409).send({ error: "It is being sent now." });
    }
    return reply.code(204).send();
  });

  app.get("/mail/send/:id", async (request, reply) => {
    const { id } = request.params as { id: string };
    const info = sendQueue.status(id);
    if (!info) return reply.code(404).send({ error: "Send request not found" });
    return info;
  });

  app.post("/mail/send/:id/cancel", async (request, reply) => {
    const { id } = request.params as { id: string };
    const status = sendQueue.cancel(id);

    if (!status) {
      return reply.code(404).send({ error: "Send request not found" });
    }
    if (status !== "cancelled") {
      return reply.code(409).send({ error: "Message already sent", status });
    }
    return reply.code(200).send({ id, status });
  });

  const recordUnsubscribe = async (from: string, autoArchive: boolean | undefined) => {
    if (deps.rules) await deps.rules.unsubscribed(senderAddress(from), autoArchive ?? false);
  };
  const unsubscribeOptions = z.object({ autoArchive: z.boolean().optional() }).default({});

  // RFC 8058: one POST to the https URL from the message's own header, made
  // by the server with SSRF guards (public addresses only, no redirects).
  app.post("/accounts/:accountId/messages/:messageId/unsubscribe/one-click", async (request, reply) => {
    const params = z.object({ accountId: z.string(), messageId: z.string() }).parse(request.params);
    const { autoArchive } = unsubscribeOptions.parse(request.body ?? {});
    const account = await deps.accounts.getAccount(params.accountId);
    if (!account || account.userId !== demoUserId) {
      return reply.code(404).send({ error: "Account not found" });
    }
    const { mailbox } = mailboxQuery.parse(request.query);
    const message = (await findMessage(request, account, params.messageId, mailbox))?.message;
    if (!message) return reply.code(404).send({ error: "Message not found" });
    const url = message.unsubscribe?.url;
    if (!message.unsubscribe?.oneClick || !url) {
      return reply.code(400).send({ error: "No one-click unsubscribe" });
    }
    try {
      await (deps.oneClickUnsubscribe ?? postOneClickUnsubscribe)(url);
    } catch (error) {
      return reply.code(502).send({ error: error instanceof Error ? error.message : "Unsubscribe failed" });
    }
    await recordUnsubscribe(message.from, autoArchive);
    return reply.code(202).send({ ok: true });
  });

  // URL-only lists open in the browser; the app still remembers the sender.
  app.put("/unsubscribed", async (request, reply) => {
    if (!deps.rules) return reply.code(404).send({ error: "Not available" });
    const body = z.object({
      address: z.string().min(3).max(320),
      autoArchive: z.boolean().nullable()
    }).parse(request.body);
    return deps.rules.unsubscribed(body.address, body.autoArchive);
  });

  // Sends the mailto: unsubscribe request stored from the message's own
  // List-Unsubscribe header; the client never supplies the recipient.
  app.post(
    "/accounts/:accountId/messages/:messageId/unsubscribe",
    async (request, reply) => {
      const params = z.object({
        accountId: z.string(),
        messageId: z.string()
      }).parse(request.params);
      const account = await deps.accounts.getAccount(params.accountId);
      if (!account || account.userId !== demoUserId) {
        return reply.code(404).send({ error: "Account not found" });
      }

      const { mailbox } = mailboxQuery.parse(request.query);
      // Mailbox-aware: the same UID in INBOX is another message with another list.
      const message = (await findMessage(request, account, params.messageId, mailbox))?.message;
      if (!message) {
        return reply.code(404).send({ error: "Message not found" });
      }
      const mailto = message.unsubscribe?.mailto;
      if (!mailto) {
        return reply.code(400).send({ error: "No mailto unsubscribe address" });
      }

      await deps.sender.send(account, {
        accountId: account.id,
        to: [mailto.address],
        subject: mailto.subject ?? "unsubscribe",
        text: mailto.body ?? "unsubscribe"
      });
      // Not through afterSent (no follow-up or contacts), so counted here.
      if (deps.metrics) deps.metrics.sends += 1;
      await recordUnsubscribe(message.from, unsubscribeOptions.parse(request.body ?? {}).autoArchive);
      return reply.code(202).send({ ok: true });
    }
  );

  // Open event streams; ended before shutdown so a connected app cannot keep
  // app.close() waiting forever.
  const openStreams = new Set<() => void>();
  app.addHook("preClose", async () => {
    for (const end of [...openStreams]) end();
  });

  // Server-sent events: one "new-mail" event per alert while the app is open.
  // Carries sender and subject, so it shares the local-only mail gate.
  app.get("/events", async (request, reply) => {
    const events = deps.events;
    if (!events) return reply.code(404).send({ error: "Not available" });
    if (!canReadAttachments(request)) {
      return reply.code(403).send({ error: "Events are only available locally." });
    }
    reply.hijack();
    reply.raw.writeHead(200, {
      "content-type": "text/event-stream",
      "cache-control": "no-store",
      connection: "keep-alive"
    });
    reply.raw.write(": connected\n\n");
    const unsubscribe = events.subscribe((event) => {
      reply.raw.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
    });
    // Comments keep idle proxies and the client's receive timeout from closing it.
    const keepAlive = setInterval(() => reply.raw.write(": ping\n\n"), 25_000);
    const end = () => {
      if (!openStreams.delete(end)) return;
      clearInterval(keepAlive);
      unsubscribe();
      reply.raw.end();
    };
    openStreams.add(end);
    request.raw.once("close", end);
  });

  app.post("/devices/push-token", async (request, reply) => {
    const body = pushTokenSchema.parse(request.body);

    await deps.accounts.savePushTarget({
      userId: demoUserId,
      platform: body.platform,
      deviceToken: body.token
    });

    return reply.code(202).send({ ok: true });
  });
}

// The mail server's own reply (never the secret) tells IMAP from SMTP
// rejections apart; Naver also needs IMAP enabled and an app password.
// Remote images stay blocked unless the client asks with ?remoteImages=allow.
function safeHtmlFields(content: IncomingMessageContent, query: unknown) {
  if (!content.html) return { html: "", remoteImageCount: 0, trackerCount: 0 };
  const allowRemoteImages =
    (query as { remoteImages?: unknown } | null)?.remoteImages === "allow";
  const { html, remoteImageCount, trackerCount } = sanitizeHtml(content.html, { allowRemoteImages });
  return { html: html.trim() ? html : "", remoteImageCount, trackerCount };
}

function credentialFailureMessage(account: MailAccount, error: unknown): string {
  const detail = error as { responseText?: unknown; response?: unknown };
  const serverReply = typeof detail.responseText === "string"
    ? `IMAP: ${detail.responseText}`
    : typeof detail.response === "string"
      ? `SMTP: ${detail.response}`
      : undefined;
  const parts = ["로그인 정보가 올바르지 않습니다."];
  if (account.providerId === "naver") {
    parts.push(
      "네이버 메일 환경설정에서 IMAP/SMTP 사용을 켜고, 2단계 인증을 쓰면 애플리케이션 비밀번호(영문·숫자 12자리)를 입력하세요."
    );
  }
  if (serverReply) parts.push(`(${serverReply})`);
  return parts.join(" ");
}

function flagState(message: IncomingMessageSummary) {
  return { seen: message.seen ?? false, flagged: message.flagged ?? false };
}
