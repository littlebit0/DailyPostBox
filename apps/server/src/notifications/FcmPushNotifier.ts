import { createPrivateKey, sign, type KeyObject } from "node:crypto";
import type { IncomingMessageSummary } from "../domain/types.js";
import type { PushNotifier, PushOptions, PushSummary, PushTarget } from "./PushNotifier.js";
import { apnsSummaryPayload } from "./ApnsPushNotifier.js";

/** The fields used from a Firebase service account JSON key. */
export interface FcmServiceAccount {
  project_id: string;
  client_email: string;
  private_key: string;
}

type Fetch = (url: string, init: { method: string; headers: Record<string, string>; body: string; signal: AbortSignal }) =>
  Promise<{ status: number; json(): Promise<unknown> }>;

const tokenUrl = "https://oauth2.googleapis.com/token";
const scope = "https://www.googleapis.com/auth/firebase.messaging";
const requestTimeoutMs = 10_000;
const retryDelaysMs = [1_000, 5_000];

/**
 * Android push through FCM HTTP v1. Only sender, subject and message id are
 * sent (Google sees this metadata); the app fetches the body itself.
 */
export class FcmPushNotifier implements PushNotifier {
  private readonly key: KeyObject;
  private cachedToken?: { value: string; expiresAt: number };

  constructor(
    private readonly account: FcmServiceAccount,
    private readonly removeTarget: (target: PushTarget) => Promise<void>,
    private readonly fetchImpl: Fetch = fetch as unknown as Fetch,
    private readonly wait: (ms: number) => Promise<void> = (ms) => new Promise((r) => setTimeout(r, ms)),
    private readonly now: () => number = Date.now,
    /** Unread mail for the home screen widget; omitted, the widget is left as it is. */
    private readonly unreadCount?: (userId: string) => Promise<number>,
    /** Called once per device a push is sent to (cost measurement). */
    private readonly onDelivery?: () => void
  ) {
    this.key = createPrivateKey(account.private_key);
  }

  async notifyNewMessage(
    targets: PushTarget[],
    message: IncomingMessageSummary,
    options: PushOptions = {}
  ): Promise<void> {
    await this.deliverAll(targets, (token, unread) => fcmMessage(token, message, options, unread));
  }

  async notifySummary(targets: PushTarget[], summary: PushSummary): Promise<void> {
    await this.deliverAll(targets, (token, unread) => fcmSummaryMessage(token, summary, unread));
  }

  /** [payload] gets each user's unread count, counted once per user. */
  private async deliverAll(
    targets: PushTarget[],
    payload: (token: string, unread?: number) => object
  ): Promise<void> {
    const androidTargets = targets.filter((target) => target.platform === "android");
    const counts = new Map<string, Promise<number | undefined>>();
    const countFor = (userId: string) => {
      let count = counts.get(userId);
      if (!count) {
        count = this.unreadCount ? this.unreadCount(userId).catch(() => undefined) : Promise.resolve(undefined);
        counts.set(userId, count);
      }
      return count;
    };
    await Promise.all(androidTargets.map(async (target) =>
      this.deliver(target, payload(target.deviceToken, await countFor(target.userId)))));
  }

  // Never rejects: errors are logged and retried a bounded number of times.
  private async deliver(target: PushTarget, payload: object): Promise<void> {
    this.onDelivery?.();
    for (let attempt = 0; ; attempt += 1) {
      let status = 0;
      let reason: string | undefined;
      try {
        const response = await this.post(
          `https://fcm.googleapis.com/v1/projects/${this.account.project_id}/messages:send`,
          JSON.stringify(payload),
          { authorization: `Bearer ${await this.accessToken()}` }
        );
        status = response.status;
        if (status === 200) return;
        reason = errorCode(await response.json().catch(() => undefined));
      } catch (error) {
        reason = error instanceof Error ? error.message : String(error);
      }
      if (status === 401) this.cachedToken = undefined;
      const retryable = status === 0 || status === 401 || status === 429 || status >= 500;
      if (retryable && attempt < retryDelaysMs.length) {
        await this.wait(retryDelaysMs[attempt]);
        continue;
      }
      console.warn("push:fcm-rejected", { status, reason, device: target.deviceToken.slice(0, 8) });
      if (isDeadToken(status, reason)) await this.removeTarget(target).catch(() => undefined);
      return;
    }
  }

  private async accessToken(): Promise<string> {
    if (this.cachedToken && this.cachedToken.expiresAt - 60_000 > this.now()) {
      return this.cachedToken.value;
    }
    const issuedAt = Math.floor(this.now() / 1000);
    const assertion = signServiceAccountJwt(this.key, this.account.client_email, issuedAt);
    const response = await this.post(
      tokenUrl,
      new URLSearchParams({
        grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
        assertion
      }).toString(),
      { "content-type": "application/x-www-form-urlencoded" }
    );
    const body = (await response.json()) as { access_token?: string; expires_in?: number };
    if (response.status !== 200 || !body.access_token) {
      throw new Error(`FCM token request failed (${response.status})`);
    }
    this.cachedToken = {
      value: body.access_token,
      expiresAt: this.now() + (body.expires_in ?? 3600) * 1000
    };
    return body.access_token;
  }

  private async post(url: string, body: string, headers: Record<string, string>) {
    return this.fetchImpl(url, {
      method: "POST",
      headers: { "content-type": "application/json", ...headers },
      body,
      signal: AbortSignal.timeout(requestTimeoutMs)
    });
  }
}

export function signServiceAccountJwt(key: KeyObject, clientEmail: string, issuedAt: number): string {
  const encode = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const header = encode({ alg: "RS256", typ: "JWT" });
  const claims = encode({ iss: clientEmail, scope, aud: tokenUrl, iat: issuedAt, exp: issuedAt + 3600 });
  const signature = sign("sha256", Buffer.from(`${header}.${claims}`), key);
  return `${header}.${claims}.${signature.toString("base64url")}`;
}

/** Per-account Android channel, so users can mute one account in system settings. */
export function androidChannelId(accountId: string): string {
  return `mail_${accountId.replace(/[^A-Za-z0-9_-]/g, "_").slice(0, 60)}`;
}

/** Data keys the Android widget reads while the app is not running (strings only). */
function widgetData(unread: number | undefined, preview: boolean): Record<string, string> {
  if (unread === undefined) return {};
  return { unread: String(unread), ...(preview ? { preview: "1" } : {}) };
}

export function fcmMessage(
  token: string,
  message: IncomingMessageSummary,
  options: PushOptions = {},
  unread?: number
) {
  // Without preview the lock screen shows neither sender nor subject.
  const preview = options.preview !== false;
  return {
    message: {
      token,
      notification: {
        title: preview ? (message.from || "새 메일").slice(0, 200) : "새 메일",
        body: preview ? (message.subject || "(제목 없음)").slice(0, 500) : "새 메일이 도착했습니다"
      },
      // Opened by the app on tap; strings only, as FCM requires.
      data: {
        accountId: message.accountId,
        providerMessageId: message.providerMessageId,
        ...widgetData(unread, preview)
      },
      android: {
        priority: "high",
        notification: { channel_id: androidChannelId(message.accountId), tag: message.accountId }
      }
    }
  };
}

/** Several messages as one alert, with the same wording as on Apple devices. */
export function fcmSummaryMessage(token: string, summary: PushSummary, unread?: number) {
  const { alert } = apnsSummaryPayload(summary).aps;
  return {
    message: {
      token,
      notification: { title: alert.title, body: alert.body },
      data: { accountId: summary.accountId, ...widgetData(unread, false) },
      android: {
        priority: "high",
        notification: { channel_id: androidChannelId(summary.accountId), tag: summary.accountId }
      }
    }
  };
}

function errorCode(body: unknown): string | undefined {
  const error = (body as { error?: { status?: string; details?: Array<{ errorCode?: string }> } })?.error;
  return error?.details?.find((item) => item.errorCode)?.errorCode ?? error?.status;
}

// UNREGISTERED: the app was uninstalled or the token rotated. INVALID_ARGUMENT
// is not treated as dead: it also means a malformed request, and deleting a
// good device for our own bug would silence it for good.
export function isDeadToken(status: number, reason: string | undefined): boolean {
  return status === 404 || reason === "UNREGISTERED";
}
