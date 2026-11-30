import { randomUUID } from "node:crypto";
import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import type { OutgoingMessageDraft } from "../domain/types.js";

export type ScheduledStatus = "scheduled" | "sending" | "failed";

export interface ScheduledSend {
  id: string;
  accountId: string;
  /** JSON-safe draft: text and forward references, never attachment bytes. */
  draft: OutgoingMessageDraft;
  sendAt: string;
  status: ScheduledStatus;
  error?: string;
  createdAt: string;
}

export interface ScheduleClock {
  now(): number;
  setTimeout(callback: () => void, ms: number): unknown;
  clearTimeout(handle: unknown): void;
}

const realClock: ScheduleClock = {
  now: () => Date.now(),
  setTimeout: (callback, ms) => setTimeout(callback, ms),
  clearTimeout: (handle) => clearTimeout(handle as NodeJS.Timeout)
};

// setTimeout overflows above ~24.8 days; longer waits re-arm when it fires.
const maxTimerMs = 2 ** 31 - 1;
export const maxScheduleAheadMs = 366 * 24 * 60 * 60_000;
export const maxScheduledPerAccount = 100;

/**
 * Mail to send later, kept on disk so the server sends it at the chosen time
 * even after a restart, while the app is closed. Sent entries are removed;
 * failed ones stay so the user can see why and rewrite them.
 */
export class ScheduledSendStore {
  private readonly entries = new Map<string, ScheduledSend>();
  private readonly timers = new Map<string, unknown>();
  private writeChain: Promise<void> = Promise.resolve();
  private readonly inFlight = new Set<Promise<void>>();
  // Like SendQueue: a backlog after a restart must not open 100 SMTP
  // connections or load every forwarded attachment at once.
  private activeSends = 0;
  private readonly waiters: Array<() => void> = [];
  maxConcurrentSends = 4;
  /** Sends one due entry; set by the routes, which own the send pipeline. */
  onDue: (entry: ScheduledSend) => Promise<void> = async () => {
    throw new Error("Scheduled sending is not ready.");
  };

  constructor(
    private readonly filePath: string | undefined,
    private readonly clock: ScheduleClock = realClock
  ) {}

  async load(): Promise<void> {
    if (this.filePath) {
      try {
        const saved = JSON.parse(await readFile(this.filePath, "utf8")) as ScheduledSend[];
        for (const entry of saved) this.entries.set(entry.id, entry);
      } catch (error) {
        if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
      }
    }
    for (const entry of this.entries.values()) {
      // A send cut off by a restart may or may not have gone out: report it
      // instead of sending twice.
      if (entry.status === "sending") {
        entry.status = "failed";
        entry.error = "The server stopped while sending; check Sent before sending again.";
      }
      if (entry.status === "scheduled") this.arm(entry);
    }
    await this.persist();
  }

  list(accountIds: Set<string>): ScheduledSend[] {
    return [...this.entries.values()]
      .filter((entry) => accountIds.has(entry.accountId))
      .sort((a, b) => Date.parse(a.sendAt) - Date.parse(b.sendAt));
  }

  get(id: string): ScheduledSend | undefined {
    return this.entries.get(id);
  }

  countFor(accountId: string): number {
    return [...this.entries.values()].filter((entry) => entry.accountId === accountId).length;
  }

  async add(accountId: string, draft: OutgoingMessageDraft, sendAt: Date): Promise<ScheduledSend> {
    const entry: ScheduledSend = {
      id: randomUUID(),
      accountId,
      draft,
      sendAt: sendAt.toISOString(),
      status: "scheduled",
      createdAt: new Date(this.clock.now()).toISOString()
    };
    this.entries.set(entry.id, entry);
    try {
      await this.persist();
    } catch (error) {
      // A request that reported failure must not become a live schedule
      // with the next successful write.
      this.entries.delete(entry.id);
      throw error;
    }
    this.arm(entry);
    return entry;
  }

  /**
   * Replaces the draft and/or moves the time. Only a new time schedules a
   * failed entry again: editing its text must not send it right away (it
   * may already have gone out).
   */
  async update(
    id: string,
    change: { sendAt?: Date; draft?: OutgoingMessageDraft }
  ): Promise<ScheduledSend | undefined> {
    const entry = this.entries.get(id);
    if (!entry || entry.status === "sending") return undefined;
    const before = { ...entry };
    if (change.sendAt) entry.sendAt = change.sendAt.toISOString();
    if (change.draft) entry.draft = change.draft;
    if (change.sendAt) {
      entry.status = "scheduled";
      entry.error = undefined;
    }
    try {
      await this.persist();
    } catch (error) {
      // A change reported as failed must not reach the mail that is sent.
      Object.assign(entry, before);
      if (before.error === undefined) delete entry.error;
      throw error;
    }
    if (entry.status === "scheduled") this.arm(entry);
    return entry;
  }

  /** false while it is being sent: it is too late to stop it. */
  async cancel(id: string): Promise<boolean> {
    const entry = this.entries.get(id);
    if (!entry || entry.status === "sending") return false;
    this.disarm(id);
    this.entries.delete(id);
    try {
      await this.persist();
    } catch (error) {
      // The file still has it, so a restart would send it: keep it listed.
      this.entries.set(id, entry);
      if (entry.status === "scheduled") this.arm(entry);
      throw error;
    }
    return true;
  }

  async removeAccount(accountId: string): Promise<void> {
    for (const entry of [...this.entries.values()]) {
      if (entry.accountId !== accountId) continue;
      this.disarm(entry.id);
      this.entries.delete(entry.id);
    }
    await this.persist();
  }

  /** Stops future sends and waits for one being sent (and its state write). */
  async stop(): Promise<void> {
    for (const id of [...this.timers.keys()]) this.disarm(id);
    await Promise.all([...this.inFlight]);
    await this.writeChain.catch(() => undefined);
  }

  private arm(entry: ScheduledSend): void {
    this.disarm(entry.id);
    const wait = Math.max(0, Date.parse(entry.sendAt) - this.clock.now());
    this.timers.set(entry.id, this.clock.setTimeout(() => {
      this.timers.delete(entry.id);
      if (Date.parse(entry.sendAt) > this.clock.now()) {
        this.arm(entry); // long wait: re-armed in steps
        return;
      }
      const sending = this.fire(entry.id);
      this.inFlight.add(sending);
      void sending.finally(() => this.inFlight.delete(sending));
    }, Math.min(wait, maxTimerMs)));
  }

  private disarm(id: string): void {
    const timer = this.timers.get(id);
    if (timer !== undefined) this.clock.clearTimeout(timer);
    this.timers.delete(id);
  }

  private async fire(id: string): Promise<void> {
    if (!this.entries.has(id)) return;
    // Waiting for a slot keeps it "scheduled": a crash now loses nothing,
    // and only a send really started is reported as cut off after a restart.
    await this.acquire();
    const entry = this.entries.get(id);
    if (!entry || entry.status !== "scheduled") {
      this.release();
      return;
    }
    // Moved later while waiting for the slot: its new timer sends it.
    if (Date.parse(entry.sendAt) > this.clock.now()) {
      this.release();
      if (!this.timers.has(id)) this.arm(entry);
      return;
    }
    entry.status = "sending";
    try {
      try {
        await this.persist();
        await this.onDue(entry);
      } finally {
        this.release();
      }
      this.entries.delete(id);
    } catch (error) {
      entry.status = "failed";
      entry.error = error instanceof Error ? error.message : String(error);
    }
    await this.persist().catch((error: unknown) => {
      console.warn("scheduled-send:persist-failed", {
        error: error instanceof Error ? error.message : String(error)
      });
    });
  }

  private async acquire(): Promise<void> {
    if (this.activeSends < this.maxConcurrentSends) {
      this.activeSends += 1;
      return;
    }
    await new Promise<void>((resolve) => this.waiters.push(resolve));
  }

  private release(): void {
    const next = this.waiters.shift();
    if (next) next(); // the slot passes straight to the next send
    else this.activeSends -= 1;
  }

  private persist(): Promise<void> {
    const filePath = this.filePath;
    if (!filePath) return Promise.resolve();
    const snapshot = JSON.stringify([...this.entries.values()], null, 2);
    this.writeChain = this.writeChain.catch(() => undefined).then(async () => {
      await mkdir(dirname(filePath), { recursive: true });
      const temp = `${filePath}.tmp`;
      // Drafts hold addresses and text: readable by the owner only.
      await writeFile(temp, snapshot, { mode: 0o600 });
      await rename(temp, filePath);
    });
    return this.writeChain;
  }
}
