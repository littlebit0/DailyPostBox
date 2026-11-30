import type { IncomingMessageSummary } from "../domain/types.js";

export interface PushTarget {
  userId: string;
  deviceToken: string;
  platform: "ios" | "android" | "macos" | "windows" | "web";
}

export interface PushOptions {
  /** false: the alert shows no sender or subject (lock-screen privacy). */
  preview?: boolean;
}

/** Several messages announced as one alert. */
export interface PushSummary {
  accountId: string;
  emailAddress: string;
  count: number;
  /** Mail that waited out the quiet hours. */
  afterQuiet: boolean;
}

export interface PushNotifier {
  notifyNewMessage(
    targets: PushTarget[],
    message: IncomingMessageSummary,
    options?: PushOptions
  ): Promise<void>;
  notifySummary(targets: PushTarget[], summary: PushSummary): Promise<void>;
}

export class NoopPushNotifier implements PushNotifier {
  async notifyNewMessage(targets: PushTarget[], message: IncomingMessageSummary): Promise<void> {
    // Mail content (subject, sender) never goes to logs.
    console.info("push:new-message", {
      targets: targets.length,
      accountId: message.accountId
    });
  }

  async notifySummary(targets: PushTarget[], summary: PushSummary): Promise<void> {
    console.info("push:summary", {
      targets: targets.length,
      accountId: summary.accountId,
      count: summary.count
    });
  }
}
