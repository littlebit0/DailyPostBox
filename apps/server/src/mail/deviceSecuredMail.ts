// Mail the app signed and/or encrypted on the device arrives here finished:
// the server checks its outer shape and relays the bytes unchanged. It never
// sees a private key, and for encrypted mail never the plaintext.

// Header names lower-cased, folded lines joined. Null without the CRLF CRLF
// that ends the header block (SMTP needs CRLF line endings throughout).
export function rawHeaders(raw: Buffer): Map<string, string> | null {
  const text = raw.toString("latin1");
  const end = text.indexOf("\r\n\r\n");
  if (end < 0) return null;
  const headers = new Map<string, string>();
  for (const line of text.slice(0, end).replace(/\r\n[ \t]+/g, " ").split("\r\n")) {
    const colon = line.indexOf(":");
    if (colon <= 0) return null;
    const name = line.slice(0, colon).trim().toLowerCase();
    // A repeated header (two From lines) could make readers disagree on it.
    if (headers.has(name) && ["from", "content-type", "bcc", "message-id"].includes(name)) return null;
    headers.set(name, line.slice(colon + 1).trim());
  }
  return headers;
}

const param = (value: string, name: string) =>
  new RegExp(`(?:^|;)\\s*${name}\\s*=\\s*(?:"([^"]*)"|([^;\\s]+))`, "i").exec(value)?.slice(1).find(Boolean)?.toLowerCase();

/**
 * Why a device-built message cannot be relayed, or its Message-ID. Only
 * S/MIME (RFC 8551) and PGP/MIME (RFC 3156) signed or encrypted messages
 * from the account's own address are accepted, so this path cannot send
 * arbitrary raw mail; Bcc must not be in the headers recipients see.
 */
export function checkDeviceSecuredMail(
  raw: Buffer,
  accountAddress: string
): { error: string } | { messageId?: string } {
  const headers = rawHeaders(raw);
  if (!headers) return { error: "The message must have CRLF headers followed by a blank line." };
  if (headers.has("bcc")) return { error: "Bcc must not be in the message headers." };
  const from = headers.get("from") ?? "";
  const address = (/<([^>]+)>/.exec(from)?.[1] ?? from).trim().toLowerCase();
  if (address !== accountAddress.trim().toLowerCase()) {
    return { error: "The message must be from the account's own address." };
  }
  const type = headers.get("content-type") ?? "";
  const media = type.split(";")[0].trim().toLowerCase();
  const protocol = param(type, "protocol");
  const smimeType = param(type, "smime-type");
  const secured =
    (media === "multipart/signed" &&
      ["application/pkcs7-signature", "application/x-pkcs7-signature", "application/pgp-signature"].includes(protocol ?? "")) ||
    (media === "multipart/encrypted" && protocol === "application/pgp-encrypted") ||
    ((media === "application/pkcs7-mime" || media === "application/x-pkcs7-mime") &&
      ["enveloped-data", "authenveloped-data", "signed-data"].includes(smimeType ?? ""));
  if (!secured) return { error: "Only signed or encrypted S/MIME or PGP/MIME messages are accepted." };
  const messageId = headers.get("message-id");
  return { messageId: messageId && /^<[^<>\s]+>$/.test(messageId) ? messageId : undefined };
}
