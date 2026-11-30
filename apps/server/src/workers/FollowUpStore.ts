import { randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import type { IncomingMessageSummary } from "../domain/types.js";

/** A received message the user wants to answer later. */
export interface ReplyLaterMark {
  accountId: string;
  providerMessageId: string;
  /** Folder holding it; UIDs repeat across folders. Older saves lack it: INBOX. */
  mailbox: string;
  /** Its Message-ID header, so sending a reply can clear the mark. */
  messageId?: string;
  markedAt: string;
}

/** A sent message to remind about when nobody answered it in time. */
export interface FollowUp {
  id: string;
  accountId: string;
  /** Message-ID header of the sent mail; a reply names it. */
  messageId: string;
  subject: string;
  to: string[];
  dueAt: string;
  createdAt: string;
}

export interface FollowUpClock {
  now(): number;
  setTimeout(callback: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
}

const realClock: FollowUpClock = {
  now: () => Date.now(),
  setTimeout: (callback, ms) => setTimeout(callback, ms),
  clearTimeout: (handle) => clearTimeout(handle as NodeJS.Timeout)
};
const maxTimerMs = 2 ** 31 - 1;
export const maxFollowUpDays = 30;

interface Saved {
  replyLater: ReplyLaterMark[];
  followUps: FollowUp[];
}

/**
 * Whether stored mail already answers [followUp]. Checked again when it comes
 * due: the save that should have ended it on the reply may have failed.
 */
export function answeredInInbox(
  messages: readonly IncomingMessageSummary[],
  followUp: Pick<FollowUp, "accountId" | "messageId">
): boolean {
  return messages.some((message) =>
    message.accountId === followUp.accountId &&
    (message.inReplyTo === followUp.messageId || (message.references ?? []).includes(followUp.messageId)));
}

const persistRetryMs = 60_000;

const inbox = "INBOX";
const markKey = (accountId: string, providerMessageId: string, mailbox: string) =>
  JSON.stringify([accountId, mailbox, providerMessageId]);

/**
 * "Reply later" marks and "remind me if nobody answers" follow-ups, kept on
 * disk (they span days). A follow-up ends when a reply arrives or its time
 * comes, when [onDue] announces it once.
 */
export class FollowUpStore {
  private readonly marks = new Map<string, ReplyLaterMark>();
  private readonly followUps = new Map<string, FollowUp>();
  private readonly timers = new Map<string, unknown>();
  private writeChain: Promise<void> = Promise.resolve();

  constructor(
    private readonly filePath: string | undefined,
    private readonly onDue: (followUp: FollowUp) => Promise<void>,
    private readonly clock: FollowUpClock = realClock,
    /**
     * Reminders already due at startup wait this long, so the first sync
     * can import a reply that came in while the server was off.
     */
    private readonly startupGraceMs = 10 * 60_000,
    // Tests inject a failing write here.
    private readonly write: typeof writeFile = writeFile
  ) {}

  async load(): Promise<void> {
    if (this.filePath) {
      try {
        const saved = JSON.parse(await readFile(this.filePath, "utf8")) as Partial<Saved>;
        for (const item of saved.replyLater ?? []) {
          const mark = { ...item, mailbox: item.mailbox ?? inbox };
          this.marks.set(markKey(mark.accountId, mark.providerMessageId, mark.mailbox), mark);
        }
        for (const item of saved.followUps ?? []) this.followUps.set(item.id, item);
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      }
    }
    const earliest = this.clock.now() + this.startupGraceMs;
    for (const item of this.followUps.values()) this.arm(item, earliest);
  }

  // Reply later

  listMarks(accountIds: Set<string>): ReplyLaterMark[] {
    return [...this.marks.values()]
      .filter((mark) => accountIds.has(mark.accountId))
      .sort((a, b) => Date.parse(b.markedAt) - Date.parse(a.markedAt));
  }

  /**
   * A mark belongs to the message whose Message-ID it saved: after a
   * UIDVALIDITY reset the same UID can name another message.
   */
  isMarked(accountId: string, providerMessageId: string, messageId?: string, mailbox = inbox): boolean {
    const mark = this.marks.get(markKey(accountId, providerMessageId, mailbox));
    return mark !== undefined && (mark.messageId === undefined || mark.messageId === messageId);
  }

  async mark(message: IncomingMessageSummary): Promise<ReplyLaterMark> {
    return this.serial(async () => {
      const mark: ReplyLaterMark = {
        accountId: message.accountId,
        providerMessageId: message.providerMessageId,
        mailbox: message.mailbox,
        messageId: message.messageId,
        markedAt: new Date(this.clock.now()).toISOString()
      };
      const key = markKey(mark.accountId, mark.providerMessageId, mark.mailbox);
      const before = this.marks.get(key);
      this.marks.set(key, mark);
      try {
        await this.persist();
      } catch (error) {
        // Reported as failed, so a later write must not save it either.
        if (before) this.marks.set(key, before);
        else this.marks.delete(key);
        throw error;
      }
      return mark;
    });
  }

  async unmark(accountId: string, providerMessageId: string, mailbox = inbox): Promise<boolean> {
    return this.serial(async () => {
      const key = markKey(accountId, providerMessageId, mailbox);
      const before = this.marks.get(key);
      if (!before) return false;
      this.marks.delete(key);
      try {
        await this.persist();
      } catch (error) {
        this.marks.set(key, before);
        throw error;
      }
      return true;
    });
  }

  /** A sent reply clears the "reply later" mark of the message it answers. */
  async replied(accountId: string, inReplyTo: string | undefined): Promise<void> {
    return this.serial(async () => {
      if (!inReplyTo) return;
      await this.dropMarks([...this.marks].filter(
        ([, mark]) => mark.accountId === accountId && mark.messageId === inReplyTo
      ));
    });
  }

  /**
   * Removes exactly these marks. A retry after a failed save leaves alone a
   * mark the user set again in the meantime (a different object).
   */
  private async dropMarks(targets: Array<[string, ReplyLaterMark]>): Promise<void> {
    const current = targets.filter(([key, mark]) => this.marks.get(key) === mark);
    if (current.length === 0) return;
    for (const [key] of current) this.marks.delete(key);
    try {
      await this.persist();
    } catch (error) {
      // Still in the file: keep it until a later try saves the removal.
      for (const [key, mark] of current) this.marks.set(key, mark);
      this.retryLater(() => this.serial(() => this.dropMarks(current)));
      throw error;
    }
  }

  // Follow-ups

  listFollowUps(accountIds: Set<string>): FollowUp[] {
    return [...this.followUps.values()]
      .filter((item) => accountIds.has(item.accountId))
      .sort((a, b) => Date.parse(a.dueAt) - Date.parse(b.dueAt));
  }

  async addFollowUp(
    item: Omit<FollowUp, "id" | "createdAt">
  ): Promise<FollowUp> {
    return this.serial(async () => {
      const followUp: FollowUp = {
        ...item,
        id: randomUUID(),
        createdAt: new Date(this.clock.now()).toISOString()
      };
      this.followUps.set(followUp.id, followUp);
      try {
        await this.persist();
      } catch (error) {
        // Not listed as waiting when it was never saved or timed.
        this.followUps.delete(followUp.id);
        throw error;
      }
      this.arm(followUp);
      return followUp;
    });
  }

  async cancelFollowUp(id: string): Promise<boolean> {
    return this.serial(async () => {
      const item = this.followUps.get(id);
      if (!item) return false;
      this.followUps.delete(id);
      this.disarm(id);
      try {
        await this.persist();
      } catch (error) {
        // Still in the file, so it would come back after a restart: keep it.
        this.followUps.set(id, item);
        this.arm(item);
        throw error;
      }
      return true;
    });
  }

  /** Incoming mail that answers a sent message ends its follow-up. */
  async incoming(message: IncomingMessageSummary): Promise<void> {
    return this.serial(async () => {
      const answered = new Set([message.inReplyTo, ...(message.references ?? [])].filter(Boolean));
      if (answered.size === 0) return;
      const removed: FollowUp[] = [];
      for (const item of [...this.followUps.values()]) {
        if (item.accountId === message.accountId && answered.has(item.messageId)) {
          this.followUps.delete(item.id);
          this.disarm(item.id);
          removed.push(item);
        }
      }
      if (removed.length === 0) return;
      try {
        await this.persist();
      } catch (error) {
        for (const item of removed) {
          this.followUps.set(item.id, item);
          this.arm(item);
        }
        this.retryLater(() => this.incoming(message));
        throw error;
      }
    });
  }

  async removeAccount(accountId: string): Promise<void> {
    return this.serial(async () => {
      for (const [key, mark] of this.marks) if (mark.accountId === accountId) this.marks.delete(key);
      for (const item of [...this.followUps.values()]) {
        if (item.accountId !== accountId) continue;
        this.followUps.delete(item.id);
        this.disarm(item.id);
      }
      await this.persist();
    });
  }

  stop(): void {
    for (const id of [...this.timers.keys()]) this.disarm(id);
    for (const timer of this.retries) this.clock.clearTimeout(timer);
    this.retries.clear();
  }

  private readonly retries = new Set<unknown>();

  /** Retries an automatic change whose save failed, until one save works. */
  private retryLater(change: () => Promise<void>): void {
    const timer = this.clock.setTimeout(() => {
      this.retries.delete(timer);
      void change().catch(() => undefined);
    }, persistRetryMs);
    this.retries.add(timer);
  }

  private arm(item: FollowUp, notBefore = 0): void {
    this.disarm(item.id);
    const wait = Math.max(0, Math.max(Date.parse(item.dueAt), notBefore) - this.clock.now());
    this.timers.set(item.id, this.clock.setTimeout(() => {
      this.timers.delete(item.id);
      if (Math.max(Date.parse(item.dueAt), notBefore) > this.clock.now()) {
        return this.arm(item, notBefore);
      }
      void this.fire(item.id);
    }, Math.min(wait, maxTimerMs)));
  }

  private disarm(id: string): void {
    const timer = this.timers.get(id);
    if (timer !== undefined) this.clock.clearTimeout(timer);
    this.timers.delete(id);
  }

  private async fire(id: string): Promise<void> {
    const item = await this.serial(async () => {
      const item = this.followUps.get(id);
      if (!item) return undefined;
      // Announced once: removed before the push so a crash cannot repeat it.
      this.followUps.delete(id);
      try {
        await this.persist();
      } catch (error) {
        // Not announced yet: keep it and try again a minute later.
        this.followUps.set(id, item);
        this.arm(item, this.clock.now() + persistRetryMs);
        console.warn("follow-up:persist-failed", {
          error: error instanceof Error ? error.message : String(error)
        });
        return undefined;
      }
      return item;
    });
    if (!item) return;
    // Outside the queue: a slow push must not hold up other changes.
    try {
      await this.onDue(item);
    } catch (error) {
      console.warn("follow-up:notify-failed", {
        error: error instanceof Error ? error.message : String(error)
      });
    }
  }

  private queue: Promise<unknown> = Promise.resolve();

  /**
   * Runs one change, its save and any rollback before the next change starts,
   * so a later save never writes a change that is about to be rolled back.
   */
  private serial<T>(change: () => Promise<T>): Promise<T> {
    const run = this.queue.then(change, change);
    this.queue = run.catch(() => undefined);
    return run;
  }

  private persist(): Promise<void> {
    const filePath = this.filePath;
    if (!filePath) return Promise.resolve();
    const snapshot: Saved = {
      replyLater: [...this.marks.values()],
      followUps: [...this.followUps.values()]
    };
    this.writeChain = this.writeChain.catch(() => undefined).then(async () => {
      await mkdir(dirname(filePath), { recursive: true });
      const temp = `${filePath}.tmp`;
      // Subjects and addresses: readable by the owner only.
      await this.write(temp, JSON.stringify(snapshot, null, 2), { mode: 0o600 });
      await rename(temp, filePath);
    });
    return this.writeChain;
  }
}
