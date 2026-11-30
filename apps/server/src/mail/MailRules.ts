import { randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import type { IncomingMessageSummary } from "../domain/types.js";
import type { MessageCategory } from "./classifyMessage.js";

export type SenderDecision = "allow" | "block" | MessageCategory;

export interface MailRule {
  id: string;
  field: "from" | "subject";
  /** Case-insensitive substring. */
  contains: string;
  category?: MessageCategory;
  markRead?: boolean;
  /** "archive", "trash", or a folder path. */
  moveTo?: string;
}

export interface MailRulesSettings {
  /** New senders wait in "screening" until allowed, blocked or classified. */
  screening: boolean;
  /** Newsletters are stored and listed but raise no notification. */
  muteNewsletters: boolean;
  rules: MailRule[];
  /** Lowercased address -> the user's decision. */
  senders: Record<string, SenderDecision>;
  /** Senders the user unsubscribed from; autoArchive files their later mail away. */
  unsubscribed: Record<string, { at: string; autoArchive: boolean }>;
}

export const defaultMailRules: MailRulesSettings = {
  screening: false,
  muteNewsletters: true,
  rules: [],
  senders: {},
  unsubscribed: {}
};

export interface RuleOutcome {
  message: IncomingMessageSummary;
  notify: boolean;
  markRead: boolean;
  moveTo?: string;
}

/** The address inside "Name <a@b.c>", lowercased; the whole value otherwise. */
export function senderAddress(from: string): string {
  const match = /<([^<>\s]+@[^<>\s]+)>/.exec(from);
  return (match?.[1] ?? from.split(",")[0]).trim().toLowerCase();
}

/**
 * Decides, for one newly arrived message, its category, whether it alerts,
 * and what the user's rules do with it. [knownSender] tells whether mail
 * from this address was stored before (then it is not "new").
 */
export function applyRules(
  settings: MailRulesSettings,
  message: IncomingMessageSummary,
  knownSender: boolean
): RuleOutcome {
  const address = senderAddress(message.from);
  const decision = settings.senders[address];
  let result: IncomingMessageSummary = { ...message };
  let markRead = false;
  let moveTo: string | undefined;

  // Blocked senders are hidden at list time; their mail never alerts.
  if (decision === "block") return { message: result, notify: false, markRead: false };
  if (settings.screening && !decision && !knownSender) {
    result = { ...result, screening: true };
  }

  for (const rule of settings.rules) {
    const haystack = (rule.field === "from" ? message.from : message.subject).toLowerCase();
    if (!rule.contains || !haystack.includes(rule.contains.toLowerCase())) continue;
    if (rule.category) result.category = rule.category;
    if (rule.markRead) markRead = true;
    if (rule.moveTo && !moveTo) moveTo = rule.moveTo;
  }
  // The sender decision wins over rules, as effectiveMessage shows it later.
  if (decision && decision !== "allow") result.category = decision;

  // Mail that still comes after unsubscribing goes straight to the archive.
  if (!moveTo && settings.unsubscribed?.[address]?.autoArchive) moveTo = "archive";

  // A move or mark-read silences the alert only once it happened; the worker checks that.
  const notify = !result.screening &&
    !(settings.muteNewsletters && result.category === "newsletter");
  return { message: result, notify, markRead, moveTo };
}

/**
 * Whether an alert waiting to go out (grouped or held for quiet hours) may
 * still go, under the sender decisions in force now: blocked, still screened
 * and muted newsletter mail stays silent.
 */
export function stillAlerts(
  settings: MailRulesSettings,
  message: Pick<IncomingMessageSummary, "category" | "screening"> & { from?: string }
): boolean {
  const decision = settings.senders[senderAddress(message.from ?? "")];
  if (decision === "block") return false;
  const screening = decision ? false : message.screening === true;
  const category = decision && decision !== "allow" ? decision : message.category;
  return !screening && !(settings.muteNewsletters && category === "newsletter");
}

/** What arrival decided for a message a rule moved out of INBOX. */
export interface MovedState {
  accountId: string;
  messageId: string;
  category?: IncomingMessageSummary["category"];
  screening?: boolean;
}

// Bounds the record of moved mail; the oldest entries go first.
const maxMoved = 1000;
// Same for senders whose mail passed screening.
const maxKnownSenders = 5000;

/** Saved screening decisions and rules (`mail-rules.json`). */
export class MailRulesStore {
  private settings: MailRulesSettings = structuredClone(defaultMailRules);
  // Keyed by Message-ID: the destination UID is not always reported.
  private moved: MovedState[] = [];
  // "accountId address" of senders whose mail was accepted, kept even after
  // that mail is archived or deleted.
  private knownSenders: string[] = [];
  private writeChain: Promise<void> = Promise.resolve();

  constructor(private readonly filePath: string | undefined) {}

  async load(): Promise<void> {
    if (!this.filePath) return;
    try {
      const { moved, knownSenders, ...saved } = JSON.parse(await readFile(this.filePath, "utf8")) as
        Partial<MailRulesSettings> & { moved?: MovedState[]; knownSenders?: string[] };
      this.settings = { ...structuredClone(defaultMailRules), ...saved };
      this.moved = moved ?? [];
      this.knownSenders = knownSenders ?? [];
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
  }

  get(): MailRulesSettings {
    return structuredClone(this.settings);
  }

  async update(change: Partial<Omit<MailRulesSettings, "senders">>): Promise<MailRulesSettings> {
    this.settings = {
      ...this.settings,
      ...change,
      rules: (change.rules ?? this.settings.rules).map((rule) => ({ ...rule, id: rule.id || randomUUID() }))
    };
    await this.persist();
    return this.get();
  }

  /** Records an unsubscribe; null forgets the sender. */
  async unsubscribed(address: string, autoArchive: boolean | null): Promise<MailRulesSettings> {
    const unsubscribed = { ...this.settings.unsubscribed };
    // Same key applyRules looks up, whatever form the caller sent.
    const key = senderAddress(address);
    if (autoArchive === null) delete unsubscribed[key];
    else unsubscribed[key] = { at: unsubscribed[key]?.at ?? new Date().toISOString(), autoArchive };
    this.settings = { ...this.settings, unsubscribed };
    await this.persist();
    return this.get();
  }

  async decide(address: string, decision: SenderDecision | null): Promise<MailRulesSettings> {
    const senders = { ...this.settings.senders };
    const key = address.trim().toLowerCase();
    if (decision === null) delete senders[key];
    else senders[key] = decision;
    this.settings = { ...this.settings, senders };
    await this.persist();
    return this.get();
  }

  /** Keeps a moved message's category and screening for other-folder lists. */
  async rememberMoved(accountId: string, message: IncomingMessageSummary): Promise<void> {
    const messageId = message.messageId;
    if (!messageId) return;
    this.moved = [
      ...this.moved.filter((item) => item.accountId !== accountId || item.messageId !== messageId),
      { accountId, messageId, category: message.category, screening: message.screening }
    ].slice(-maxMoved);
    await this.persist();
  }

  movedState(accountId: string, messageId: string | undefined): MovedState | undefined {
    return messageId === undefined
      ? undefined
      : this.moved.find((item) => item.accountId === accountId && item.messageId === messageId);
  }

  isKnownSender(accountId: string, address: string): boolean {
    return this.knownSenders.includes(`${accountId} ${address}`);
  }

  async rememberSender(accountId: string, address: string): Promise<void> {
    if (this.isKnownSender(accountId, address)) return;
    this.knownSenders = [...this.knownSenders, `${accountId} ${address}`].slice(-maxKnownSenders);
    await this.persist();
  }

  async removeAccount(accountId: string): Promise<void> {
    this.moved = this.moved.filter((item) => item.accountId !== accountId);
    this.knownSenders = this.knownSenders.filter((key) => !key.startsWith(`${accountId} `));
    await this.persist();
  }

  private persist(): Promise<void> {
    const filePath = this.filePath;
    if (!filePath) return Promise.resolve();
    const snapshot = JSON.stringify(
      { ...this.settings, moved: this.moved, knownSenders: this.knownSenders }, null, 2);
    this.writeChain = this.writeChain.catch(() => undefined).then(async () => {
      await mkdir(dirname(filePath), { recursive: true });
      const temp = `${filePath}.tmp`;
      await writeFile(temp, snapshot, { mode: 0o600 });
      await rename(temp, filePath);
    });
    return this.writeChain;
  }
}

/**
 * How a stored message shows now: the user's later decisions about its
 * sender win over what was decided when it arrived. Null: hidden (blocked).
 */
export function effectiveMessage<T extends IncomingMessageSummary>(
  settings: MailRulesSettings,
  message: T
): T | null {
  const decision = settings.senders[senderAddress(message.from)];
  if (decision === "block") return null;
  if (!decision) return message;
  const { screening: _screening, ...rest } = message;
  return (decision === "allow" ? rest : { ...rest, category: decision }) as T;
}
