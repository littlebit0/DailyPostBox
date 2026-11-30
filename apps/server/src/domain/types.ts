export type MailProtocol = "imap" | "pop3";

export type AuthMode = "oauth2" | "password" | "app-password";

export type ProviderId =
  | "gmail"
  | "outlook"
  | "naver"
  | "daum"
  | "custom";

export interface MailProviderConfig {
  id: ProviderId;
  displayName: string;
  authModes: AuthMode[];
  incoming: {
    protocol: MailProtocol;
    host: string;
    port: number;
    secure: boolean;
    supportsIdle: boolean;
  };
  outgoing: {
    host: string;
    port: number;
    secure: boolean;
  };
  oauth?: {
    authorizationUrl: string;
    tokenUrl: string;
    scopes: string[];
  };
}

export interface IncomingCapabilities {
  idle: boolean;
  move: boolean;
  specialUse: boolean;
  condstore: boolean;
  /** ISO time of the login that reported these capabilities. */
  checkedAt: string;
}

export interface MailAccount {
  id: string;
  userId: string;
  providerId: ProviderId;
  emailAddress: string;
  displayName?: string;
  signature?: string;
  /** Where the signature goes; missing means both, as before the option. */
  signatureUse?: { newMail: boolean; replies: boolean };
  authMode: AuthMode;
  incomingProtocol: MailProtocol;
  encryptedSecretRef: string;
  syncStatus?: "idle" | "validating" | "syncing" | "error";
  /** Set while the background thread-metadata backfill runs; clients keep refreshing. */
  threadBackfill?: "running";
  syncError?: string;
  syncErrorCode?: "authentication";
  initialSync?: {
    includePreviousMessages: boolean;
    limit: number | "all";
  };
  lastSyncedAt?: Date;
  incomingCapabilities?: IncomingCapabilities;
  /** Minutes between checks for servers without IDLE; missing: the server default. */
  pollIntervalMinutes?: 1 | 5 | 15;
  // Missing means on, so accounts stored before this field keep notifying.
  notificationsEnabled?: boolean;
  /** The user turned AI summary and reply drafts off for this account. */
  aiDisabled?: boolean;
  /** "vip": only senders on the VIP list. Missing: derived from notificationsEnabled. */
  notificationLevel?: "all" | "vip" | "off";
  // Every message up to this UID was checked by a completed sync, in the
  // mailbox numbering named by syncedUidValidity (IMAP sends a bigint).
  syncedUid?: number;
  syncedUidValidity?: string;
  // UIDVALIDITY of the synced mailbox, as a string (IMAP sends a bigint).
  uidValidity?: string;
  // Folders the user picked for a role when the server's guess was wrong.
  mailboxRoles?: Partial<Record<"sent" | "drafts" | "trash" | "junk" | "archive", string>>;
  connectionOverride?: {
    incoming?: {
      host: string;
      port: number;
      secure: boolean;
      supportsIdle?: boolean;
    };
    outgoing?: {
      host: string;
      port: number;
      secure: boolean;
    };
  };
  createdAt: Date;
  updatedAt: Date;
}

export interface IncomingMessageSummary {
  accountId: string;
  providerMessageId: string;
  mailbox: string;
  from: string;
  subject: string;
  snippet?: string;
  receivedAt: Date;
  // When the mail server stored the message (IMAP INTERNALDATE), unlike
  // receivedAt, which is the sender-set Date header.
  arrivedAt?: Date;
  hasAttachments: boolean;
  // undefined: not checked yet (synced before this field existed); null: no header.
  unsubscribe?: ListUnsubscribe | null;
  category?: "person" | "notification" | "newsletter";
  /** From a new sender while screening was on; waits for allow/block/classify. */
  screening?: boolean;
  messageId?: string;
  inReplyTo?: string;
  references?: string[];
  gmailThreadId?: string;
  seen?: boolean;
  flagged?: boolean;
}

export interface ListUnsubscribe {
  url?: string;
  mailto?: { address: string; subject?: string; body?: string };
  // RFC 8058 one-click: the server POSTs to `url` (see oneClickUnsubscribe.ts).
  oneClick: boolean;
}

export interface MessageFlagChange {
  seen?: boolean;
  flagged?: boolean;
}

export type AuthenticationFailure = "dmarc" | "spf" | "dkim";

export interface IncomingMessageContent {
  text: string;
  truncated: boolean;
  links: IncomingMessageLink[];
  security: MessageSecurity;
  invite?: CalendarInvite;
  /** The invite's iCalendar text, for replying to it; never sent to the client as is. */
  inviteSource?: string;
  authenticationFailures?: AuthenticationFailure[];
  unsubscribe?: ListUnsubscribe | null;
  /** Raw HTML alternative. Must go through sanitizeHtml before leaving the server. */
  html?: string;
  attachments: IncomingMessageAttachment[];
  // Read from the server on each body fetch, so messages saved before reply
  // support still get a Message-ID without a stored-data migration.
  thread?: MessageThreadHeaders;
}

export interface MessageSecurity {
  signed: "smime" | "openpgp" | null;
  encrypted: "smime" | "openpgp" | null;
  /** True only when [signature] is "verified". */
  verified: boolean;
  signature?: SignatureCheck;
}

/** Outcome of checking a signed message's signature. */
export interface SignatureCheck {
  // verified: signature good (S/MIME: certificate of the sender, chained to a
  // trusted root; OpenPGP: key from the mail's own Autocrypt header).
  // invalid: the content was changed or the signature is broken.
  // mismatch: the signing certificate is someone other than the sender.
  // untrusted: good signature, certificate not chained to a trusted root.
  // expired: good signature from the sender's trusted certificate, but the
  // certificate has expired (now, or before the signing time it claims).
  // unknown_signer: no key to check an OpenPGP signature with.
  status: "verified" | "invalid" | "mismatch" | "untrusted" | "expired" | "unknown_signer" | "unsupported";
  signer?: string;
  keySource?: "autocrypt" | "certificate";
  /**
   * The key the verified signature was checked with, lower-case hex: the
   * SHA-256 of the signer certificate (S/MIME) or the OpenPGP key
   * fingerprint. Lets the app save exactly that key, nothing else in the mail.
   */
  signerKey?: string;
}

export interface IncomingMessageAttachment {
  part: string;
  filename: string;
  contentType: string;
  /** Encoded size reported by IMAP, so slightly larger than the file. */
  size: number;
}

export interface AttachmentDownload {
  filename: string;
  contentType: string;
  stream: NodeJS.ReadableStream;
  close: () => Promise<void>;
}

export interface MessageThreadHeaders {
  /** Display name of the first sender, for spoofing warnings. */
  fromName?: string;
  messageId?: string;
  references: string[];
  replyTo: string[];
  to: string[];
  cc: string[];
}

export interface CalendarInvite {
  method: string | null;
  summary: string;
  /** ISO 8601: UTC "Z", date only for all-day, or wall-clock without offset when the zone is unknown. */
  start: string;
  end: string | null;
  allDay: boolean;
  location: string | null;
  organizer: string | null;
  recurring: boolean;
}

export interface IncomingMessageLink {
  url: string;
  label: string;
}

export interface OutgoingMessageDraft {
  accountId: string;
  to: string[];
  cc?: string[];
  bcc?: string[];
  subject: string;
  html?: string;
  text?: string;
  inReplyTo?: string;
  references?: string[];
  /** iTIP REPLY (RFC 5546) sent as the text/calendar part. */
  calendarReply?: string;
  /** Remind after this many days if nobody answers (kept for recovery). */
  followUpDays?: number;
  // Original attachments to forward; the server fetches them from IMAP at send time.
  forwardOf?: {
    messageId: string;
    parts: string[];
    /** Attach the whole original as message/rfc822 (e.g. image-only HTML mail with no text body). */
    includeOriginal?: boolean;
    /** UIDVALIDITY when a later send was scheduled; a changed one means the UID may name other mail. */
    uidValidity?: string;
    /** Folder of the original; missing means INBOX. */
    mailbox?: string;
    /** Filled by the server from the original message, for the failed-send draft. */
    attachments?: IncomingMessageAttachment[];
  };
  /** Bytes resolved from forwardOf right before sending; never kept in the queue. */
  forwardedAttachments?: Array<{
    filename: string;
    contentType: string;
    content: Buffer;
  }>;
  /**
   * Files the user attached in the composer. `content` is dropped once the
   * send settles, so a failed draft keeps only the names and sizes.
   */
  attachments?: Array<{
    filename: string;
    contentType: string;
    size: number;
    content?: Buffer;
  }>;
  /**
   * A complete message the app signed and/or encrypted on the device, sent
   * byte for byte to to/cc/bcc. Dropped once the send settles, like
   * attachment bytes; never stored or logged.
   */
  raw?: Buffer;
  /** The Message-ID header inside [raw]. */
  rawMessageId?: string;
}
