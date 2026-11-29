import type { IncomingMessageSummary } from "../domain/types.js";
import type { PushNotifier, PushTarget } from "./PushNotifier.js";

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

  async notifyNewMessage(_targets: PushTarget[], message: IncomingMessageSummary): Promise<void> {
    const event: MailEvent = {
      type: "new-mail",
      accountId: message.accountId,
      providerMessageId: message.providerMessageId,
      from: message.from,
      subject: message.subject
    };
    for (const listener of this.listeners) listener(event);
  }
}

/** Fans one alert out to every platform's notifier; one failing never stops the rest. */
export class CompositePushNotifier implements PushNotifier {
  constructor(private readonly notifiers: PushNotifier[]) {}

  async notifyNewMessage(targets: PushTarget[], message: IncomingMessageSummary): Promise<void> {
    await Promise.all(
      this.notifiers.map((notifier) =>
        notifier.notifyNewMessage(targets, message).catch((error: unknown) => {
          console.warn("push:notifier-failed", {
            error: error instanceof Error ? error.message : String(error)
          });
        })
      )
    );
  }
}
