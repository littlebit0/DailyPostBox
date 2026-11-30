import type { IncomingMessageSummary } from "../domain/types.js";
import type { PushNotifier, PushOptions, PushSummary, PushTarget } from "./PushNotifier.js";
import { apnsSummaryPayload } from "./ApnsPushNotifier.js";

export interface MailEvent {
  type: "new-mail";
  accountId: string;
  providerMessageId: string;
  from: string;
  subject: string;
}

/**
 * Alerts for apps without a push service of their own (Windows): while the
 * app runs it keeps GET /events open and shows the alert itself. Nothing is
 * stored; an app that is closed simply misses the alert, as on any desktop
 * mail app without a push service.
 */
export class EventStreamNotifier implements PushNotifier {
  private readonly listeners = new Set<(event: MailEvent) => void>();

  subscribe(listener: (event: MailEvent) => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  get subscriberCount(): number {
    return this.listeners.size;
  }

  async notifyNewMessage(
    _targets: PushTarget[],
    message: IncomingMessageSummary,
    options: PushOptions = {}
  ): Promise<void> {
    // Without preview the alert shows neither sender nor subject.
    const preview = options.preview !== false;
    this.emit({
      type: "new-mail",
      accountId: message.accountId,
      providerMessageId: message.providerMessageId,
      from: preview ? message.from : "새 메일",
      subject: preview ? message.subject : "새 메일이 도착했습니다"
    });
  }

  /** A summary is one alert with no message to open (empty providerMessageId). */
  async notifySummary(_targets: PushTarget[], summary: PushSummary): Promise<void> {
    const { alert } = apnsSummaryPayload(summary).aps;
    this.emit({
      type: "new-mail",
      accountId: summary.accountId,
      providerMessageId: "",
      from: alert.title,
      subject: alert.body
    });
  }

  private emit(event: MailEvent): void {
    for (const listener of this.listeners) listener(event);
  }
}

/** Fans one alert out to every platform's notifier; one failing never stops the rest. */
export class CompositePushNotifier implements PushNotifier {
  constructor(private readonly notifiers: PushNotifier[]) {}

  async notifyNewMessage(
    targets: PushTarget[],
    message: IncomingMessageSummary,
    options?: PushOptions
  ): Promise<void> {
    await this.each((notifier) => notifier.notifyNewMessage(targets, message, options));
  }

  async notifySummary(targets: PushTarget[], summary: PushSummary): Promise<void> {
    await this.each((notifier) => notifier.notifySummary(targets, summary));
  }

  private async each(send: (notifier: PushNotifier) => Promise<void>): Promise<void> {
    await Promise.all(
      this.notifiers.map((notifier) =>
        send(notifier).catch((error: unknown) => {
          console.warn("push:notifier-failed", {
            error: error instanceof Error ? error.message : String(error)
          });
        })
      )
    );
  }
}
