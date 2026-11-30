import { ImapFlow } from "imapflow";
import type {
  FetchMessageObject,
  MessageStructureObject,
  SearchObject
} from "imapflow";
import { simpleParser } from "mailparser";
import { detectMessageSecurity } from "./messageSecurity.js";
import { openOpaqueSigned, verifyOpaqueSignedMessage, verifySignedMessage } from "./signatureVerification.js";
import { parseAuthenticationFailures } from "./authenticationResults.js";
import type { OAuthTokenManager } from "../auth/OAuthTokenManager.js";
import type {
  AttachmentDownload,
  CalendarInvite,
  SignatureCheck,
  IncomingMessageAttachment,
  IncomingMessageContent,
  IncomingMessageLink,
  IncomingMessageSummary,
  ListUnsubscribe,
  MailAccount,
  MessageFlagChange,
  MessageThreadHeaders
} from "../domain/types.js";
import { getProvider } from "../providers/providerRegistry.js";
import {
  resolveIncomingSettings,
  supportsImapIdle
} from "../providers/resolveConnectionSettings.js";
import type { SecretResolver } from "../security/SecretResolver.js";
import type { MailReceiver } from "./MailReceiver.js";
import {
  batchLimit,
  cursorUid,
  latestUidSearchQuery,
  newestFirstUidBatches
} from "./imapSequenceRanges.js";
import { isAuthenticationFailure } from "./authenticationFailure.js";
import {
  classificationHeaderNames,
  classifyMessage,
  parseRawHeaders
} from "./classifyMessage.js";
import { Readable } from "node:stream";
import { originalMessageFilename } from "./forwarding.js";
import {
  decodeTransferEncoding,
  extractAttachments,
  rawAttachmentFetch
} from "./attachments.js";
import { extractMessageLinks } from "./messageLinks.js";
import { parseCalendarInvite } from "./calendarInvite.js";
import { parseListUnsubscribe, readHeader } from "./listUnsubscribe.js";
import { MAX_HEADER_BYTES, boundMessageId, parseMessageIds } from "./threading.js";
import { detectImapCapabilities } from "./imapCapabilities.js";
import { createExistsQueue } from "./existsQueue.js";
import { toMailboxInfo, type ListedMailbox, type MailboxInfo } from "./mailboxes.js";

export type { ImapSyncCursor } from "./imapSequenceRanges.js";
import type { ImapSyncCursor } from "./imapSequenceRanges.js";

export interface ImapSyncResult {
  uidValidity: string;
  // Newest UID that existed when the sync opened the mailbox.
  highestUid?: number;
}

export class ImapReceiver implements MailReceiver {
  static readonly maxBodyBytes = 2 * 1024 * 1024;
  static readonly maxSignedSourceBytes = 10 * 1024 * 1024;

  constructor(
    private readonly secrets: SecretResolver,
    private readonly oauthTokens: OAuthTokenManager
  ) {}

  async testConnection(account: MailAccount): Promise<void> {
    const client = await this.createClient(account);
    try {
      await client.connect();
      this.recordCapabilities(account, client);
    } finally {
      await client.logout().catch(() => undefined);
    }
  }

  async fetchLatest(
    account: MailAccount,
    mailbox = "INBOX",
    limit: number | "all" = 25
  ): Promise<IncomingMessageSummary[]> {
    const messages: IncomingMessageSummary[] = [];
    await this.fetchLatestBatches(account, mailbox, limit, async (batch) => {
      messages.push(...batch);
    });
    return messages;
  }

  async fetchLatestBatches(
    account: MailAccount,
    mailbox: string,
    limit: number | "all",
    onBatch: (messages: IncomingMessageSummary[]) => Promise<void>,
    cursor?: ImapSyncCursor,
    // Runs on the fetching connection before any message is read; it may
    // return a new limit (a fresh import after the numbering changed).
    onMailboxOpened?: (uidValidity: string) => Promise<number | "all" | undefined>
  ): Promise<ImapSyncResult> {
    const initial = await this.withConnectionRetry(async () => {
      return this.withConnectedClient(account, async (client) => {
        const openedMailbox = await client.mailboxOpen(mailbox, {
          readOnly: true
        });
        const uidValidity = String(openedMailbox.uidValidity);
        const effectiveLimit = (await onMailboxOpened?.(uidValidity)) ?? limit;
        // A cursor from another numbering is dropped (see cursorUid).
        const afterUid = cursorUid(cursor, uidValidity);
        const uids = afterUid === undefined
          ? await this.searchLatestUids(client, openedMailbox.exists, effectiveLimit)
          : await this.searchUidsAfter(client, afterUid);
        const batches = newestFirstUidBatches(
          uids,
          batchLimit(afterUid, effectiveLimit)
        );
        const firstUids = batches.at(0);
        const newestSeen = uids.reduce(
          (newest, uid) => Math.max(newest, uid),
          afterUid ?? 0
        );

        return {
          rawUidValidity: openedMailbox.uidValidity,
          result: {
            uidValidity,
            highestUid: openedMailbox.uidNext
              ? Number(openedMailbox.uidNext) - 1
              : newestSeen || undefined
          },
          firstBatch: firstUids
            ? await this.fetchUids(client, account, mailbox, firstUids)
            : [],
          remainingBatches: batches.slice(1)
        };
      });
    });

    if (initial.firstBatch.length > 0) {
      await onBatch(initial.firstBatch);
    }

    // Some providers close long-running IMAP sessions during large initial
    // imports. Isolating each batch keeps already-saved batches visible and
    // lets a disconnected batch retry with a fresh connection.
    for (const uids of initial.remainingBatches) {
      const batch = await this.withConnectionRetry(async () => {
        return this.withConnectedClient(account, async (client) => {
          const openedMailbox = await client.mailboxOpen(mailbox, {
            readOnly: true
          });
          if (openedMailbox.uidValidity !== initial.rawUidValidity) {
            throw new Error("Mailbox UIDVALIDITY changed during import");
          }
          return this.fetchUids(client, account, mailbox, uids);
        });
      });

      if (batch.length > 0) {
        await onBatch(batch);
      }
    }
    return initial.result;
  }

  /** Re-reads headers of already stored messages (one connection, one mailbox). */
  async fetchSummariesByUid(
    account: MailAccount,
    mailbox: string,
    uids: number[]
  ): Promise<{ uidValidity: string; messages: IncomingMessageSummary[] }> {
    return this.withConnectionRetry(() =>
      this.withConnectedClient(account, async (client) => {
        const openedMailbox = await client.mailboxOpen(mailbox, { readOnly: true });
        return {
          // Callers compare this across batches: a changed UIDVALIDITY means the UIDs name other messages.
          uidValidity: String(openedMailbox.uidValidity),
          messages: uids.length === 0 ? [] : await this.fetchUids(client, account, mailbox, uids)
        };
      })
    );
  }

  // Searches the server, so messages that were never imported are found too.
  async search(
    account: MailAccount,
    query: SearchObject,
    limit = 50
  ): Promise<IncomingMessageSummary[]> {
    return this.withConnectedClient(account, async (client) => {
      await client.mailboxOpen("INBOX", { readOnly: true });
      const found = (await client.search(query, { uid: true })) || [];
      const newest = found.sort((a, b) => b - a).slice(0, limit);
      if (newest.length === 0) return [];
      const summaries = await this.fetchUids(client, account, "INBOX", newest);
      return summaries.sort(
        (a, b) => b.receivedAt.getTime() - a.receivedAt.getTime()
      );
    });
  }

  async fetchSummary(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string
  ): Promise<IncomingMessageSummary | null> {
    const uid = Number(providerMessageId);
    if (!Number.isInteger(uid) || uid <= 0) return null;
    return this.withConnectedClient(account, async (client) => {
      await client.mailboxOpen(mailbox, { readOnly: true });
      const [summary] = await this.fetchUids(client, account, mailbox, [uid]);
      return summary ?? null;
    });
  }

  async fetchMessageContent(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string
  ): Promise<IncomingMessageContent> {
    const client = await this.createClient(account);
    await client.connect();

    try {
      await client.mailboxOpen(mailbox, { readOnly: true });
      const message = await client.fetchOne(
        providerMessageId,
        {
          bodyStructure: true,
          envelope: true,
          headers: [
            "references",
            "list-unsubscribe",
            "list-unsubscribe-post",
            "authentication-results"
          ]
        },
        { uid: true }
      );
      if (!message || !message.bodyStructure) {
        throw new Error("Message body was not found on the IMAP server.");
      }
      const unsubscribe = unsubscribeFromHeaders(message.headers);
      const authenticationFailures = parseAuthenticationFailures(
        message.headers?.toString("utf8") ?? "",
        account.providerId
      );

      const security = detectMessageSecurity(message.bodyStructure);
      let signedContent: Buffer | null = null;
      if (security.signed) {
        const checked = await this.checkSignature(
          client,
          providerMessageId,
          message.envelope?.from?.[0]?.address ?? ""
        );
        security.signature = checked?.signature;
        signedContent = checked?.content ?? null;
        security.verified = security.signature?.status === "verified";
      }
      const attachments = extractAttachments(message.bodyStructure);
      const thread = toThreadHeaders(message);
      const bodyParts = selectBodyParts(message.bodyStructure);
      const calendar = await this.fetchInvite(
        client,
        providerMessageId,
        message.bodyStructure
      );
      const invite = calendar?.invite;
      const inviteSource = calendar?.source;
      // Opaque S/MIME: the body is inside the CMS, out of BODYSTRUCTURE's sight.
      // Shown whatever the check said; the status warns when it is invalid.
      if (signedContent) {
        return {
          ...(await parseSignedContent(signedContent)),
          thread,
          unsubscribe,
          authenticationFailures,
          invite,
          inviteSource,
          security
        };
      }
      let htmlFallback: IncomingMessageContent | null = null;
      let htmlLinks: IncomingMessageLink[] = [];
      let rawHtml: string | undefined;

      for (const bodyPart of bodyParts) {
        const download = await client.download(
          providerMessageId,
          bodyPart.part ?? "1",
          {
            uid: true,
            maxBytes: ImapReceiver.maxBodyBytes
          }
        );
        const content = await readBodyStream(download.content);
        const truncated = content.length >= ImapReceiver.maxBodyBytes;
        const decoded = content.toString("utf8");

        if (bodyPart.type.toLowerCase() !== "text/html") {
          const text = cleanMessageText(decoded);
          if (text) {
            return {
              text,
              truncated,
              links: htmlLinks,
              html: rawHtml,
              attachments,
              thread,
              unsubscribe,
              authenticationFailures,
              invite,
              inviteSource,
              security
            };
          }
          continue;
        }

        // A truncated HTML part is incomplete: leave html empty so the client
        // shows the complete plain-text body instead.
        if (!truncated) rawHtml ??= decoded;
        htmlLinks = mergeMessageLinks(
          htmlLinks,
          extractMessageLinks(decoded)
        );

        const parsed = await simpleParser(
          Buffer.concat([
            Buffer.from(
              "MIME-Version: 1.0\r\nContent-Type: text/html; charset=utf-8\r\n\r\n"
            ),
            content
          ]),
          {
            keepCidLinks: true,
            maxHtmlLengthToParse: ImapReceiver.maxBodyBytes
          }
        );
        const text = cleanMessageText(parsed.text ?? "");
        if (text && !htmlFallback) {
          htmlFallback = {
            text,
            truncated,
            links: htmlLinks,
            html: rawHtml,
            attachments,
            thread,
            authenticationFailures,
            invite,
            inviteSource,
            security
          };
        }
      }

      if (htmlFallback) {
        return { ...htmlFallback, links: htmlLinks, html: rawHtml, unsubscribe, invite, inviteSource };
      }
      // Image-only HTML has no extractable text but still needs html returned.
      if (rawHtml) {
        return {
          text: "",
          truncated: false,
          links: htmlLinks,
          html: rawHtml,
          attachments,
          thread,
          unsubscribe,
          authenticationFailures,
          invite,
          inviteSource,
          security
        };
      }
      return {
        text: "",
        truncated: false,
        links: [],
        attachments,
        thread,
        unsubscribe,
        authenticationFailures,
        invite,
        inviteSource,
        security
      };
    } finally {
      await client.logout().catch(() => undefined);
    }
  }

  async setFlags(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string,
    change: MessageFlagChange
  ): Promise<void> {
    await this.withConnectedClient(account, async (client) => {
      await client.mailboxOpen(mailbox);
      const options = { uid: true };
      for (const [flag, value] of [
        ["\\Seen", change.seen],
        ["\\Flagged", change.flagged]
      ] as const) {
        if (value === undefined) continue;
        const apply = value ? client.messageFlagsAdd : client.messageFlagsRemove;
        await apply.call(client, providerMessageId, [flag], options);
      }
    });
  }

  async listMailboxes(account: MailAccount): Promise<MailboxInfo[]> {
    return this.withConnectedClient(account, async (client) =>
      toMailboxInfo((await client.list()) as ListedMailbox[])
    );
  }

  /**
   * Messages in [mailbox] (the Sent folder) that answer any of [messageIds],
   * by In-Reply-To or References, for showing the user's own replies in a
   * conversation. Capped: a long thread searches its newest 20 ids (pass
   * them newest first).
   */
  async findReplies(
    account: MailAccount,
    mailbox: string,
    messageIds: string[],
    limit = 50
  ): Promise<IncomingMessageSummary[]> {
    // Callers pass newest first; the newest 20 are the likeliest parents.
    const ids = [...new Set(messageIds)].slice(0, 20);
    if (ids.length === 0) return [];
    return this.withConnectedClient(account, async (client) => {
      await client.mailboxOpen(mailbox, { readOnly: true });
      const criteria: SearchObject[] = ids.flatMap((id): SearchObject[] => [
        { header: { "in-reply-to": id } },
        { header: { references: id } }
      ]);
      const found = (await client.search(
        criteria.length === 1 ? criteria[0] : { or: criteria },
        { uid: true }
      )) || [];
      const newest = found.sort((a, b) => b - a).slice(0, limit);
      if (newest.length === 0) return [];
      return this.fetchUids(client, account, mailbox, newest);
    });
  }

  /** Newest messages of any mailbox, read live (other mailboxes are not stored). */
  async listMessages(
    account: MailAccount,
    mailbox: string,
    limit = 50
  ): Promise<IncomingMessageSummary[]> {
    return this.withConnectedClient(account, async (client) => {
      const opened = await client.mailboxOpen(mailbox, { readOnly: true });
      const uids = await this.searchLatestUids(client, opened.exists, limit);
      const newest = uids.sort((a, b) => b - a).slice(0, limit);
      if (newest.length === 0) return [];
      const summaries = await this.fetchUids(client, account, mailbox, newest);
      return summaries.sort((a, b) => b.receivedAt.getTime() - a.receivedAt.getTime());
    });
  }

  /** imapflow falls back to COPY + \\Deleted + EXPUNGE when MOVE is missing. */
  async moveMessage(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string,
    destination: string
  ): Promise<string | undefined> {
    return this.withConnectedClient(account, async (client) => {
      await client.mailboxOpen(mailbox);
      const moved = await client.messageMove(providerMessageId, destination, { uid: true });
      if (!moved) throw new Error("The mail server did not move the message.");
      // The UID in the destination, when the server reports it (UIDPLUS COPYUID).
      const uid = moved.uidMap?.get(Number(providerMessageId));
      return uid === undefined ? undefined : String(uid);
    });
  }

  async deleteMessage(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string
  ): Promise<void> {
    await this.withConnectedClient(account, async (client) => {
      await client.mailboxOpen(mailbox);
      const deleted = await client.messageDelete(providerMessageId, { uid: true });
      if (!deleted) throw new Error("The mail server did not delete the message.");
    });
  }

  /**
   * Current read/star state of the given UIDs. UIDs missing from the result
   * were expunged or moved away elsewhere. Rejects when UIDVALIDITY changed.
   */
  async fetchFlagStates(
    account: MailAccount,
    mailbox: string,
    uids: number[],
    uidValidity?: string
  ): Promise<Map<number, MessageFlagChange>> {
    return this.withConnectedClient(account, async (client) => {
      const opened = await client.mailboxOpen(mailbox, { readOnly: true });
      if (uidValidity !== undefined && String(opened.uidValidity) !== uidValidity) {
        throw new Error("UIDVALIDITY changed.");
      }
      const states = new Map<number, MessageFlagChange>();
      if (uids.length === 0) return states;
      for await (const message of client.fetch(uids, { uid: true, flags: true }, { uid: true })) {
        states.set(message.uid, {
          seen: message.flags?.has("\\Seen") ?? false,
          flagged: message.flags?.has("\\Flagged") ?? false
        });
      }
      return states;
    });
  }

  async downloadAttachment(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string,
    part: string
  ): Promise<AttachmentDownload | null> {
    if (part.startsWith("0.")) {
      return this.downloadSignedAttachment(account, mailbox, providerMessageId, part);
    }
    const client = await this.createClient(account);
    await client.connect();
    const close = async () => {
      await client.logout().catch(() => undefined);
    };

    try {
      await client.mailboxOpen(mailbox, { readOnly: true });
      const message = await client.fetchOne(
        providerMessageId,
        { bodyStructure: true },
        { uid: true }
      );
      const attachment: IncomingMessageAttachment | undefined = message &&
        message.bodyStructure
        ? extractAttachments(message.bodyStructure).find(
            (item) => item.part === part
          )
        : undefined;
      if (!attachment) {
        await close();
        return null;
      }

      const raw = rawAttachmentFetch(
        (message as FetchMessageObject).bodyStructure!,
        part
      );
      if (raw) {
        // shortcut: buffers the whole text part in memory; stream it if large text attachments matter.
        const fetched = await client.fetchOne(
          providerMessageId,
          { bodyParts: [raw.key] },
          { uid: true }
        );
        const bytes = fetched ? fetched.bodyParts?.get(raw.key) : undefined;
        if (!bytes) {
          await close();
          return null;
        }
        return {
          filename: attachment.filename,
          contentType: attachment.contentType,
          stream: Readable.from([decodeTransferEncoding(bytes, raw.encoding)]),
          close
        };
      }

      const download = await client.download(providerMessageId, part, {
        uid: true
      });
      return {
        filename: attachment.filename,
        contentType: attachment.contentType,
        stream: download.content,
        close
      };
    } catch (error) {
      await close();
      throw error;
    }
  }

  /** Whole RFC 822 source of one message, streamed (no part = full message). */
  async downloadMessageSource(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string
  ): Promise<AttachmentDownload | null> {
    const client = await this.createClient(account);
    await client.connect();
    const close = async () => {
      await client.logout().catch(() => undefined);
    };
    try {
      await client.mailboxOpen(mailbox, { readOnly: true });
      const download = await client.download(providerMessageId, undefined, { uid: true });
      if (!download?.content) {
        await close();
        return null;
      }
      return {
        filename: originalMessageFilename,
        contentType: "message/rfc822",
        stream: download.content,
        close
      };
    } catch (error) {
      await close();
      throw error;
    }
  }

  async watch(
    account: MailAccount,
    mailbox: string,
    onMessage: (message: IncomingMessageSummary) => Promise<void>,
    onDisconnect?: (error: Error) => void,
    onChange?: () => void
  ): Promise<() => Promise<void>> {
    if (!supportsImapIdle(account)) {
      const provider = getProvider(account.providerId);
      throw new Error(`${provider.displayName} does not support IMAP IDLE`);
    }

    const client = await this.createClient(account);
    let stopped = false;
    let disconnectReported = false;

    const reportDisconnect = (error: Error) => {
      if (stopped || disconnectReported) return;
      disconnectReported = true;
      onDisconnect?.(error);
    };

    client.on("error", reportDisconnect);
    client.on("close", () => {
      reportDisconnect(new Error("IMAP connection closed."));
    });

    try {
      await client.connect();
      this.recordCapabilities(account, client);
      await client.mailboxOpen(mailbox);
    } catch (error) {
      stopped = true;
      await client.logout().catch(() => undefined);
      throw error;
    }

    const handleExists = createExistsQueue({
      fetchNewest: (count) => this.fetchLatest(account, mailbox, count),
      onMessage,
      onError: (error) => reportDisconnect(toError(error)),
      isStopped: () => stopped
    });
    client.on("exists", (event) => {
      void handleExists(event);
    });
    // Read, starred, moved or deleted elsewhere (webmail, another app).
    client.on("flags", () => {
      if (!stopped) onChange?.();
    });
    client.on("expunge", () => {
      if (!stopped) onChange?.();
    });

    return async () => {
      stopped = true;
      await client.logout().catch(() => undefined);
    };
  }

  // Signature checks read the whole source; one that fails or is too big
  // stays unchecked rather than hiding the message. `content` is the body of
  // an opaque S/MIME signed message, which only the source carries.
  private async checkSignature(
    client: ImapFlow,
    uid: string,
    from: string
  ): Promise<{ signature?: SignatureCheck; content?: Buffer | null } | undefined> {
    try {
      const raw = await readSignedSource(client, uid);
      if (!raw) return undefined;
      const detached = await verifySignedMessage(raw, from);
      if (detached) return { signature: detached };
      const opaque = await verifyOpaqueSignedMessage(raw, from);
      return opaque ? { signature: opaque.check, content: opaque.content } : undefined;
    } catch {
      return undefined;
    }
  }

  // An attachment inside an opaque S/MIME signed message ("0.N", see signedAttachment).
  private async downloadSignedAttachment(
    account: MailAccount,
    mailbox: string,
    providerMessageId: string,
    part: string
  ): Promise<AttachmentDownload | null> {
    const client = await this.createClient(account);
    await client.connect();
    try {
      await client.mailboxOpen(mailbox, { readOnly: true });
      const raw = await readSignedSource(client, providerMessageId);
      const content = raw ? openOpaqueSigned(raw)?.content : null;
      if (!content) return null;
      const index = Number(part.slice(2)) - 1;
      const found = (await simpleParser(content)).attachments?.[index];
      if (!found) return null;
      const attachment = signedAttachment(found, index);
      return {
        filename: attachment.filename,
        contentType: attachment.contentType,
        stream: Readable.from([found.content]),
        close: async () => undefined
      };
    } finally {
      await client.logout().catch(() => undefined);
    }
  }

  // A broken invite part must never hide the message body.
  private async fetchInvite(
    client: ImapFlow,
    uid: string,
    structure: MessageStructureObject
  ): Promise<{ invite: CalendarInvite; source: string } | undefined> {
    const part = findCalendarPart(structure);
    if (!part) return undefined;
    try {
      const download = await client.download(uid, part.part ?? "1", {
        uid: true,
        maxBytes: ImapReceiver.maxBodyBytes
      });
      const raw = await readBodyStream(download.content);
      const source = decodeCalendarText(raw, part.parameters?.charset);
      const invite = parseCalendarInvite(source);
      return invite ? { invite, source } : undefined;
    } catch {
      return undefined;
    }
  }

  private async createClient(account: MailAccount): Promise<ImapFlow> {
    const incoming = resolveIncomingSettings(account);
    const secret = await this.secrets.resolve(account.encryptedSecretRef);
    const accessToken = account.authMode === "oauth2"
      ? await this.oauthTokens.accessTokenFor(account, account.encryptedSecretRef)
      : null;

    const client = new ImapFlow({
      host: incoming.host,
      port: incoming.port,
      secure: incoming.secure,
      auth: accessToken
        ? {
            user: account.emailAddress,
            accessToken
          }
        : {
            user: account.emailAddress,
            pass: secret
          },
      logger: false
    });

    // ImapFlow emits EventEmitter errors in addition to rejecting commands.
    // Keeping a listener attached prevents a transient socket timeout from
    // terminating the entire mail server process.
    client.on("error", () => undefined);
    return client;
  }

  // Callers persist the account, so the result survives restarts.
  private recordCapabilities(account: MailAccount, client: ImapFlow): void {
    // What the server reports; supportsImapIdle() decides from it (after an
    // explicit override) whether the account is watched or polled.
    account.incomingCapabilities = detectImapCapabilities(client.capabilities);
  }

  private async withConnectedClient<T>(
    account: MailAccount,
    operation: (client: ImapFlow) => Promise<T>
  ): Promise<T> {
    const client = await this.createClient(account);
    try {
      await client.connect();
      this.recordCapabilities(account, client);
      return await operation(client);
    } finally {
      await client.logout().catch(() => undefined);
    }
  }

  private async searchLatestUids(
    client: ImapFlow,
    exists: number,
    limit: number | "all"
  ): Promise<number[]> {
    const query = latestUidSearchQuery(exists, limit);
    if (!query) return [];
    return (await client.search(query, { uid: true })) || [];
  }

  private async searchUidsAfter(
    client: ImapFlow,
    afterUid: number
  ): Promise<number[]> {
    // "n:*" always matches the newest message even when its UID is below n.
    const uids = (await client.search({ uid: `${afterUid + 1}:*` }, { uid: true })) || [];
    return uids.filter((uid) => uid > afterUid);
  }

  private async fetchUids(
    client: ImapFlow,
    account: MailAccount,
    mailbox: string,
    uids: number[]
  ): Promise<IncomingMessageSummary[]> {
    const batch: IncomingMessageSummary[] = [];
    for await (const message of client.fetch(uids, {
      envelope: true,
      flags: true,
      internalDate: true,
      uid: true,
      threadId: true,
      // classificationHeaderNames already includes list-unsubscribe.
      headers: [...classificationHeaderNames, "list-unsubscribe-post", "references"]
    }, { uid: true })) {
      const summary = toIncomingMessage(account, mailbox, message);
      if (summary) batch.push(summary);
    }
    return batch;
  }

  private async withConnectionRetry<T>(
    operation: () => Promise<T>
  ): Promise<T> {
    const retryDelaysMs = [500, 1_500];

    for (let attempt = 0; ; attempt += 1) {
      try {
        return await operation();
      } catch (error) {
        if (isAuthenticationFailure(error) || attempt >= retryDelaysMs.length) {
          throw error;
        }
        await delay(retryDelaysMs[attempt]);
      }
    }
  }
}

function toIncomingMessage(
  account: MailAccount,
  mailbox: string,
  message: FetchMessageObject
): IncomingMessageSummary | null {
  const envelope = message.envelope;
  if (!envelope) return null;

  const from = envelope.from?.map((item) => item.address).filter(Boolean).join(", ") ?? "";
  const headers = parseRawHeaders(message.headers?.subarray(0, MAX_HEADER_BYTES));
  return {
    accountId: account.id,
    providerMessageId: String(message.uid),
    mailbox,
    from,
    subject: envelope.subject ?? "",
    receivedAt: envelope.date instanceof Date ? envelope.date : new Date(),
    arrivedAt: message.internalDate instanceof Date ? message.internalDate : undefined,
    hasAttachments: false,
    unsubscribe: unsubscribeFromHeaders(message.headers),
    messageId: boundMessageId(envelope.messageId),
    inReplyTo: boundMessageId(envelope.inReplyTo),
    // Only the References value: List-Id/List-Unsubscribe also carry <...> tokens.
    references: parseMessageIds(headers["references"]),
    gmailThreadId: message.threadId,
    seen: message.flags?.has("\\Seen") ?? false,
    flagged: message.flags?.has("\\Flagged") ?? false,
    category: classifyMessage(headers, from)
  };
}

function toThreadHeaders(message: FetchMessageObject): MessageThreadHeaders {
  const envelope = message.envelope;
  const addresses = (list?: Array<{ address?: string }>) =>
    list?.map((item) => item.address).filter((a): a is string => Boolean(a)) ?? [];
  // Same bounded parsing as the stored summary fields (threading.ts).
  return {
    // Bounded: a display name is shown and matched, never stored.
    fromName: envelope?.from?.[0]?.name?.slice(0, 200) || undefined,
    messageId: boundMessageId(envelope?.messageId),
    // Only the References value: List-Unsubscribe is fetched too and carries <...> tokens.
    references: parseMessageIds(
      parseRawHeaders(message.headers?.subarray(0, MAX_HEADER_BYTES))["references"]
    ),
    replyTo: addresses(envelope?.replyTo),
    to: addresses(envelope?.to),
    cc: addresses(envelope?.cc)
  };
}

function unsubscribeFromHeaders(headers: Buffer | undefined): ListUnsubscribe | null {
  const raw = headers?.toString("utf8") ?? "";
  return parseListUnsubscribe(
    readHeader(raw, "List-Unsubscribe"),
    readHeader(raw, "List-Unsubscribe-Post")
  ) ?? null;
}

function toError(error: unknown): Error {
  return error instanceof Error ? error : new Error(String(error));
}

async function delay(milliseconds: number): Promise<void> {
  await new Promise((resolve) => setTimeout(resolve, milliseconds));
}

function selectBodyParts(
  bodyStructure: MessageStructureObject
): MessageStructureObject[] {
  const candidates: MessageStructureObject[] = [];

  const visit = (part: MessageStructureObject): void => {
    if (part.disposition?.toLowerCase() === "attachment") return;
    for (const child of part.childNodes ?? []) visit(child);

    const type = part.type.toLowerCase();
    if (type === "text/plain" || type === "text/html") {
      candidates.push(part);
    }
  };

  visit(bodyStructure);
  // Read HTML alternatives first to collect anchor labels, then display the
  // cleaner plain-text alternative whenever the message provides one.
  return [
    ...candidates.filter((part) => part.type.toLowerCase() === "text/html"),
    ...candidates.filter((part) => part.type.toLowerCase() === "text/plain")
  ];
}

// An attached message (forwarded .eml) is opaque: its invite is not this mail's.
export function findCalendarPart(
  part: MessageStructureObject
): MessageStructureObject | null {
  const type = part.type.toLowerCase();
  if (type === "text/calendar") return part;
  if (type === "message/rfc822") return null;
  for (const child of part.childNodes ?? []) {
    const found = findCalendarPart(child);
    if (found) return found;
  }
  return null;
}

// ImapFlow does not convert text/calendar charsets, so decode the declared one here.
export function decodeCalendarText(raw: Buffer, charset?: string): string {
  try {
    return new TextDecoder(charset?.trim() || "utf-8").decode(raw);
  } catch {
    return raw.toString("utf8");
  }
}

// Whole source, or undefined when it is missing or too big to read.
async function readSignedSource(client: ImapFlow, uid: string): Promise<Buffer | undefined> {
  const download = await client.download(uid, undefined, {
    uid: true,
    maxBytes: ImapReceiver.maxSignedSourceBytes
  });
  if (!download?.content) return undefined;
  const raw = await readBodyStream(download.content);
  return raw.length >= ImapReceiver.maxSignedSourceBytes ? undefined : raw;
}

// IMAP part numbers never start at 0, so "0.N" names the Nth attachment
// inside the signed content without clashing with a real part.
function signedAttachment(
  attachment: { filename?: string; contentType: string; size: number },
  index: number
): IncomingMessageAttachment {
  const part = `0.${index + 1}`;
  return {
    part,
    filename: attachment.filename || `attachment-${part}`,
    contentType: attachment.contentType.toLowerCase(),
    size: attachment.size
  };
}

// The signed MIME entity, parsed like a whole message. HTML stays raw here
// and goes through sanitizeHtml on its way out, like any other body.
export async function parseSignedContent(
  content: Buffer
): Promise<Pick<IncomingMessageContent, "text" | "truncated" | "links" | "html" | "attachments">> {
  let parsed;
  try {
    parsed = await simpleParser(content, {
      keepCidLinks: true,
      maxHtmlLengthToParse: ImapReceiver.maxBodyBytes
    });
  } catch {
    // HTML too long to turn into text throws: parse again without that step,
    // so the text, attachments and signature status still come through.
    parsed = await simpleParser(content, { keepCidLinks: true, skipHtmlToText: true });
  }
  let html = typeof parsed.html === "string" && parsed.html ? parsed.html : undefined;
  // Same cap as other mail: an oversized HTML body is left out, and plain
  // text is cut at the byte limit; either marks the body truncated.
  const htmlTooBig = html !== undefined && Buffer.byteLength(html) > ImapReceiver.maxBodyBytes;
  if (htmlTooBig) html = undefined;
  let text = parsed.text ?? "";
  const textTooBig = Buffer.byteLength(text) > ImapReceiver.maxBodyBytes;
  if (textTooBig) {
    // A cut inside a multi-byte character decodes to U+FFFD: drop it.
    text = Buffer.from(text).subarray(0, ImapReceiver.maxBodyBytes).toString("utf8").replace(/\uFFFD+$/, "");
  }
  const truncated = htmlTooBig || textTooBig;
  return {
    text: cleanMessageText(text),
    truncated,
    links: html ? extractMessageLinks(html) : [],
    html,
    attachments: (parsed.attachments ?? []).map(signedAttachment)
  };
}

async function readBodyStream(
  stream: NodeJS.ReadableStream
): Promise<Buffer> {
  const chunks: Buffer[] = [];
  for await (const chunk of stream) {
    chunks.push(Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk));
  }
  return Buffer.concat(chunks);
}

function cleanMessageText(value: string): string {
  return value
    .replace(/[\u200B-\u200D\uFEFF]/g, "")
    .replace(/\u00A0/g, " ")
    .split(/\r?\n/)
    .map((line) => line.trimEnd())
    .join("\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

function mergeMessageLinks(
  current: IncomingMessageLink[],
  additions: IncomingMessageLink[]
): IncomingMessageLink[] {
  const seen = new Set(current.map((link) => `${link.url}\u0000${link.label}`));
  const merged = [...current];

  for (const link of additions) {
    const key = `${link.url}\u0000${link.label}`;
    if (seen.has(key)) continue;
    seen.add(key);
    merged.push(link);
  }
  return merged;
}
