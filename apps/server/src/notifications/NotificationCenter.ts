import { mkdir, readFile, rename, writeFile } from "node:fs/promises";
import { dirname } from "node:path";
import type { IncomingMessageSummary, MailAccount } from "../domain/types.js";
import type { PushNotifier, PushTarget } from "./PushNotifier.js";

export type NotificationLevel = "all" | "vip" | "off";

export interface QuietHours {
  /** "HH:MM", local to timeZone. start > end means the range crosses midnight. */
  start: string;
  end: string;
  /** IANA name, e.g. "Asia/Seoul". */
  timeZone: string;
  /** Saturday and Sunday are quiet all day. */
  weekends: boolean;
}

export interface NotificationSettings {
  /** Lowercased addresses whose mail always notifies, also under level "vip". */
  vips: string[];
  quietHours: QuietHours | null;
  /** false: lock-screen alerts say only "new mail", never sender or subject. */
  showPreview: boolean;
}

export const defaultNotificationSettings: NotificationSettings = {
  vips: [],
  quietHours: null,
  showPreview: true
};

interface HeldMessage {
  accountId: string;
  providerMessageId: string;
  /** Sender, so the rules in force when the quiet hours end decide. */
  from?: string;
  /** What arrival decided, for sender decisions made while it waited. */
  category?: IncomingMessageSummary["category"];
  screening?: boolean;
}

interface SavedState {
  settings: NotificationSettings;
  held: HeldMessage[];
}

export function accountLevel(account: MailAccount): NotificationLevel {
  return account.notificationLevel ?? (account.notificationsEnabled === false ? "off" : "all");
}

/** The address inside "Name <a@b.c>", lowercased; the whole value otherwise. */
export function senderAddress(from: string): string {
  const match = /<([^<>\s]+@[^<>\s]+)>/.exec(from);
  return (match?.[1] ?? from.split(",")[0]).trim().toLowerCase();
}

function localClock(now: Date, timeZone: string): { minutes: number; weekday: string } {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    hour: "2-digit",
    minute: "2-digit",
    weekday: "short",
    hourCycle: "h23"
  }).formatToParts(now);
  const get = (type: string) => parts.find((part) => part.type === type)?.value ?? "";
  return { minutes: Number(get("hour")) * 60 + Number(get("minute")), weekday: get("weekday") };
}

const toMinutes = (value: string) => {
  const [hour, minute] = value.split(":").map(Number);
  return hour * 60 + minute;
};

export function isQuiet(quiet: QuietHours | null, now: Date): boolean {
  if (!quiet) return false;
  const { minutes, weekday } = localClock(now, quiet.timeZone);
  if (quiet.weekends && (weekday === "Sat" || weekday === "Sun")) return true;
  const start = toMinutes(quiet.start);
  const end = toMinutes(quiet.end);
  if (start === end) return false;
  return start < end ? minutes >= start && minutes < end : minutes >= start || minutes < end;
}

export function isValidTimeZone(timeZone: string): boolean {
  try {
    new Intl.DateTimeFormat("en-US", { timeZone });
    return true;
  } catch {
    return false;
  }
}

export type Decision = "deliver" | "hold" | "skip";

export function decide(
  account: MailAccount,
  message: IncomingMessageSummary,
  settings: NotificationSettings,
  now: Date
): Decision {
  const level = accountLevel(account);
  if (level === "off") return "skip";
  if (level === "vip" && !settings.vips.includes(senderAddress(message.from))) return "skip";
  return isQuiet(settings.quietHours, now) ? "hold" : "deliver";
}

function heldFrom(message: IncomingMessageSummary): HeldMessage {
  return {
    accountId: message.accountId,
    providerMessageId: message.providerMessageId,
    from: message.from,
    ...(message.category !== undefined ? { category: message.category } : {}),
    ...(message.screening ? { screening: true } : {})
  };
}

export interface NotificationCenterOptions {
  /** Saved settings and held mail; in memory only when missing. */
  filePath?: string;
  /** How long to wait for more mail before alerting (default 10 s). */
  groupDelayMs?: number;
  /** How often held mail is checked against the quiet hours (default 60 s). */
  quietCheckMs?: number;
  now?: () => Date;
  /** Sender decisions made while an alert waited; false drops it (blocked sender). */
  stillAlerts?: (message: { accountId: string; from?: string; category?: IncomingMessageSummary["category"]; screening?: boolean }) => boolean;
}

/**
 * Applies the user's notification rules before anything reaches a device:
 * level and VIPs, quiet hours (held, then one summary), and grouping of
 * bursts into "N new messages".
 */
export class NotificationCenter {
  private settings: NotificationSettings = { ...defaultNotificationSettings };
  private held: HeldMessage[] = [];
  private readonly pending = new Map<string, { messages: IncomingMessageSummary[]; timer: NodeJS.Timeout }>();
  private quietTimer: NodeJS.Timeout | undefined;
  private writeChain: Promise<void> = Promise.resolve();
  private readonly now: () => Date;

  constructor(
    private readonly push: PushNotifier,
    private readonly targets: (userId: string) => Promise<PushTarget[]>,
    private readonly accountOf: (accountId: string) => Promise<MailAccount | undefined>,
    private readonly options: NotificationCenterOptions = {}
  ) {
    this.now = options.now ?? (() => new Date());
  }

  async load(): Promise<void> {
    if (!this.options.filePath) return;
    try {
      const saved = JSON.parse(await readFile(this.options.filePath, "utf8")) as Partial<SavedState>;
      this.settings = { ...defaultNotificationSettings, ...saved.settings };
      this.held = saved.held ?? [];
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "ENOENT") throw error;
    }
    // Mail held before a restart is summarized once the quiet hours are over.
    this.armQuietTimer();
  }

  getSettings(): NotificationSettings {
    return structuredClone(this.settings);
  }

  async updateSettings(settings: NotificationSettings): Promise<NotificationSettings> {
    this.settings = {
      ...settings,
      vips: [...new Set(settings.vips.map((item) => item.trim().toLowerCase()).filter(Boolean))]
    };
    await this.persist();
    this.armQuietTimer();
    await this.releaseHeldIfAwake();
    return this.getSettings();
  }

  /** Called for each newly stored message that should be announced. */
  async incoming(account: MailAccount, message: IncomingMessageSummary): Promise<void> {
    const decision = decide(account, message, this.settings, this.now());
    if (decision === "skip") return;
    if (decision === "hold") {
      this.held.push(heldFrom(message));
      try {
        await this.persist();
      } finally {
        // Armed even if the save failed: the mail is held in memory and must still be summarized.
        this.armQuietTimer();
      }
      return;
    }
    const group = this.pending.get(account.id);
    if (group) {
      group.messages.push(message);
      return;
    }
    this.pending.set(account.id, {
      messages: [message],
      timer: setTimeout(
        () => this.background(this.flush(account.id)),
        this.options.groupDelayMs ?? 10_000
      )
    });
  }

  /** Sends a single alert (snooze wake-ups) with the preview setting applied. */
  async notifyOne(userId: string, message: IncomingMessageSummary): Promise<void> {
    await this.push.notifyNewMessage(await this.targets(userId), message, {
      preview: this.settings.showPreview
    });
  }

  /** Drops pending and held alerts of a deleted account. */
  async forgetAccount(accountId: string): Promise<void> {
    const group = this.pending.get(accountId);
    if (group) clearTimeout(group.timer);
    this.pending.delete(accountId);
    const before = this.held.length;
    this.held = this.held.filter((item) => item.accountId !== accountId);
    if (this.held.length !== before) await this.persist();
  }

  stop(): void {
    for (const group of this.pending.values()) clearTimeout(group.timer);
    this.pending.clear();
    if (this.quietTimer) clearInterval(this.quietTimer);
    this.quietTimer = undefined;
  }

  private async flush(accountId: string): Promise<void> {
    const group = this.pending.get(accountId);
    this.pending.delete(accountId);
    if (!group) return;
    const account = await this.accountOf(accountId);
    if (!account) return;
    // Rules may have changed during the delay (level off, quiet hours began).
    const now = this.now();
    const deliver: IncomingMessageSummary[] = [];
    let held = false;
    for (const message of group.messages) {
      if (!this.stillAlerts(message)) continue;
      const decision = decide(account, message, this.settings, now);
      if (decision === "deliver") deliver.push(message);
      if (decision === "hold") {
        this.held.push(heldFrom(message));
        held = true;
      }
    }
    // A failed save must neither skip the release timer nor the alerts due now.
    let saveError: unknown;
    if (held) {
      try {
        await this.persist();
      } catch (error) {
        saveError = error;
      }
      this.armQuietTimer();
    }
    if (deliver.length > 0) {
      await this.deliver(account, deliver.length === 1 ? deliver[0] : deliver.length, false);
    }
    if (saveError !== undefined) throw saveError;
  }

  /** One message alerts on its own; a count becomes one "N new messages" alert. */
  private async deliver(
    account: MailAccount,
    what: IncomingMessageSummary | number,
    afterQuiet: boolean
  ): Promise<void> {
    const targets = await this.targets(account.userId);
    try {
      if (typeof what !== "number") {
        await this.push.notifyNewMessage(targets, what, { preview: this.settings.showPreview });
      } else {
        await this.push.notifySummary(targets, {
          accountId: account.id,
          emailAddress: account.emailAddress,
          count: what,
          afterQuiet
        });
      }
    } catch (error) {
      // Mail content never goes to logs.
      console.warn("push:notify-failed", {
        accountId: account.id,
        error: error instanceof Error ? error.message : String(error)
      });
    }
  }

  private armQuietTimer(): void {
    if (this.held.length === 0) {
      if (this.quietTimer) clearInterval(this.quietTimer);
      this.quietTimer = undefined;
      return;
    }
    if (this.quietTimer) return;
    // Checked periodically instead of computing the end instant: time zones
    // and DST make "next 07:00" error-prone, and a minute late is fine.
    this.quietTimer = setInterval(
      () => this.background(this.releaseHeldIfAwake()),
      this.options.quietCheckMs ?? 60_000
    );
    this.quietTimer.unref?.();
    this.background(this.releaseHeldIfAwake());
  }

  // Timer work has no caller to report to: a failed write (disk full) must
  // be logged, not crash the server through an unhandled rejection.
  private background(work: Promise<void>): void {
    work.catch((error: unknown) => {
      console.warn("notifications:background-failed", {
        error: error instanceof Error ? error.message : String(error)
      });
    });
  }

  private async releaseHeldIfAwake(): Promise<void> {
    if (this.held.length === 0 || isQuiet(this.settings.quietHours, this.now())) return;
    const held = this.held;
    this.held = [];
    try {
      await this.persist();
    } catch (error) {
      // Keep the mail held (plus any that arrived meanwhile) so the timer retries
      // and a later save does not overwrite the file with an empty list.
      this.held = [...held, ...this.held];
      throw error;
    }
    this.armQuietTimer();
    const byAccount = new Map<string, HeldMessage[]>();
    for (const item of held) {
      if (!this.stillAlerts(item)) continue;
      byAccount.set(item.accountId, [...(byAccount.get(item.accountId) ?? []), item]);
    }
    for (const [accountId, items] of byAccount) {
      const account = await this.accountOf(accountId);
      if (!account) continue;
      // Rules may have changed during the night: "off" stays silent and
      // "VIPs only" counts only senders that are VIPs now.
      const level = accountLevel(account);
      const count = items.filter((item) =>
        level === "all" ||
        (level === "vip" && item.from !== undefined &&
          this.settings.vips.includes(senderAddress(item.from)))
      ).length;
      if (count > 0) await this.deliver(account, count, true);
    }
  }

  private stillAlerts(message: Parameters<NonNullable<NotificationCenterOptions["stillAlerts"]>>[0]): boolean {
    return this.options.stillAlerts?.(message) ?? true;
  }

  private persist(): Promise<void> {
    const filePath = this.options.filePath;
    if (!filePath) return Promise.resolve();
    const state: SavedState = { settings: this.settings, held: this.held };
    // A failed write must not block every later one.
    this.writeChain = this.writeChain.catch(() => undefined).then(async () => {
      await mkdir(dirname(filePath), { recursive: true });
      const temp = `${filePath}.tmp`;
      await writeFile(temp, JSON.stringify(state, null, 2), { mode: 0o600 });
      await rename(temp, filePath);
    });
    return this.writeChain;
  }
}
