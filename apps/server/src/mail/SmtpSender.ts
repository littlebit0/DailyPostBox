import nodemailer from "nodemailer";
import type { TransportOptions } from "nodemailer";
import type { OAuthTokenManager } from "../auth/OAuthTokenManager.js";
import type { MailAccount, OutgoingMessageDraft } from "../domain/types.js";
import { resolveOutgoingSettings } from "../providers/resolveConnectionSettings.js";
import type { SecretResolver } from "../security/SecretResolver.js";
import type { MailSender, SendResult } from "./MailSender.js";

export class SmtpSender implements MailSender {
  constructor(
    private readonly secrets: SecretResolver,
    private readonly oauthTokens: OAuthTokenManager
  ) {}

  async testConnection(account: MailAccount): Promise<void> {
    const transporter = await this.createTransporter(account);
    await transporter.verify();
  }

  async send(account: MailAccount, draft: OutgoingMessageDraft): Promise<SendResult> {
    const transporter = await this.createTransporter(account);
    const result = await transporter.sendMail(mailOptions(account, draft));

    return {
      // nodemailer does not read headers out of raw mail; the device set its Message-ID.
      providerMessageId: draft.raw ? draft.rawMessageId ?? result.messageId : result.messageId,
      accepted: result.accepted.map(String),
      rejected: result.rejected.map(String)
    };
  }

  private async createTransporter(account: MailAccount) {
    const outgoing = resolveOutgoingSettings(account);
    const secret = await this.secrets.resolve(account.encryptedSecretRef);
    const accessToken = account.authMode === "oauth2"
      ? await this.oauthTokens.accessTokenFor(account, account.encryptedSecretRef)
      : null;

    const options: TransportOptions = {
      host: outgoing.host,
      port: outgoing.port,
      secure: outgoing.secure,
      requireTLS: !outgoing.secure,
      auth: (accessToken
        ? {
            type: "OAuth2",
            user: account.emailAddress,
            accessToken
          }
        : {
            user: account.emailAddress,
            pass: secret
          }) as TransportOptions["auth"]
    };

    return nodemailer.createTransport(options);
  }
}

// RFC 5322 3.6.4: References is the parent's References plus its Message-ID.
export function threadingHeaders(
  draft: Pick<OutgoingMessageDraft, "inReplyTo" | "references">
): { inReplyTo?: string; references?: string[] } {
  if (!draft.inReplyTo) return {};
  const references = [...(draft.references ?? [])];
  if (!references.includes(draft.inReplyTo)) references.push(draft.inReplyTo);
  return { inReplyTo: draft.inReplyTo, references };
}

export function mailOptions(
  account: Pick<MailAccount, "emailAddress">,
  draft: OutgoingMessageDraft
): Record<string, unknown> {
  if (draft.raw) {
    // Sent exactly as built on the device: nothing is added to a signed or
    // encrypted message. Bcc goes only into the SMTP envelope.
    return {
      envelope: {
        from: account.emailAddress,
        to: [...draft.to, ...(draft.cc ?? []), ...(draft.bcc ?? [])]
      },
      raw: draft.raw
    };
  }
  return {
    from: account.emailAddress,
    to: draft.to,
    cc: draft.cc,
    bcc: draft.bcc,
    subject: draft.subject,
    text: draft.text,
    html: draft.html,
    ...threadingHeaders(draft),
    ...(draft.calendarReply
      ? { icalEvent: { method: "REPLY", content: draft.calendarReply } }
      : {}),
    ...(draft.forwardedAttachments?.length || draft.attachments?.length
      ? {
          attachments: [
            ...(draft.forwardedAttachments ?? []),
            ...(draft.attachments ?? []).flatMap((item) =>
              item.content
                ? [{ filename: item.filename, contentType: item.contentType, content: item.content }]
                : []
            )
          ]
        }
      : {})
  };
}
